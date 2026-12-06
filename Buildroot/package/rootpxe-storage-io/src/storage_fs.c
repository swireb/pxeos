#include "storage_fs.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/fs.h>
#include <openssl/evp.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

int rx_stat_fd(int fd,struct statx *s){memset(s,0,sizeof(*s));unsigned mask=STATX_TYPE|STATX_MODE|STATX_INO|STATX_SIZE|STATX_MTIME|STATX_CTIME;return statx(fd,"",AT_EMPTY_PATH|AT_SYMLINK_NOFOLLOW|AT_STATX_FORCE_SYNC,mask,s)||((s->stx_mask&mask)!=mask)?-1:0;}
static int same_runtime(const struct statx *a,const struct statx *b){return a->stx_ino==b->stx_ino&&a->stx_dev_major==b->stx_dev_major&&a->stx_dev_minor==b->stx_dev_minor&&a->stx_mode==b->stx_mode&&a->stx_size==b->stx_size&&a->stx_mtime.tv_sec==b->stx_mtime.tv_sec&&a->stx_mtime.tv_nsec==b->stx_mtime.tv_nsec&&a->stx_ctime.tv_sec==b->stx_ctime.tv_sec&&a->stx_ctime.tv_nsec==b->stx_ctime.tv_nsec;}
struct json_object *rx_node_json(const struct statx *s){struct json_object *o=json_object_new_object();char ino[17],size[32];snprintf(ino,sizeof(ino),"%llx",(unsigned long long)s->stx_ino);snprintf(size,sizeof(size),"%llu",(unsigned long long)s->stx_size);json_object_object_add(o,"fileId",json_object_new_string(ino));json_object_object_add(o,"kind",json_object_new_string(S_ISDIR(s->stx_mode)?"dir":S_ISREG(s->stx_mode)?"file":"unsafe"));json_object_object_add(o,"size",json_object_new_string(size));return o;}
int rx_fs_open(struct storage_fs *fs,struct storage_context *c){fs->context=c;fs->root=open("/storage",O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);if(fs->root<0||rx_stat_fd(fs->root,&fs->root_stat))return -1;return 0;}
static int contained(const char *base,const char *path){size_t n=strlen(base);return !strncmp(base,path,n)&&(path[n]==0||path[n]=='/');}
static int path_allowed(struct storage_context *c,const char *path,int mutate){if(!rx_relative(path,1))return 0;if(!mutate)return !*path||contained(c->image_path,path)||contained(c->stage,path)||contained(c->lock,path);if(strcmp(rx_string(c->owner,"taskType",7),"capture"))return 0;return contained(c->stage,path)||contained(c->lock,path)||contained(c->image_path,path)||!strcmp(path,"dev")||!strcmp(path,".locks")||(!strncmp(path,c->stage,strlen(path))&&c->stage[strlen(path)]=='/');}
static int proof_key(const char *path,char key[65]){unsigned char digest[EVP_MAX_MD_SIZE];unsigned n=0;if(EVP_Digest(path,strlen(path),digest,&n,EVP_sha256(),NULL)!=1||n!=32)return -1;for(unsigned i=0;i<32;i++)snprintf(key+2*i,3,"%02x",digest[i]);return 0;}
static int proof_matches(struct json_object *proof,const char *path,const struct statx *s){struct json_object *p=NULL;char key[65];if(proof_key(path,key)||!json_object_object_get_ex(proof,key,&p))return 0;const char *id=rx_string(p,"fileId",16),*kind=rx_string(p,"kind",4);char actual[17];snprintf(actual,sizeof(actual),"%llx",(unsigned long long)s->stx_ino);if(!id||!kind||strcmp(id,actual))return 0;if(!strcmp(kind,"dir"))return S_ISDIR(s->stx_mode);if(strcmp(kind,"file")||!S_ISREG(s->stx_mode))return 0;const char *size=rx_string(p,"size",20),*seconds=rx_string(p,"mtimeSec",21),*nanos=rx_string(p,"mtimeNsec",9);if(!size||!seconds||!nanos)return 0;char expected_size[21],expected_seconds[22],expected_nanos[10];snprintf(expected_size,sizeof(expected_size),"%llu",(unsigned long long)s->stx_size);snprintf(expected_seconds,sizeof(expected_seconds),"%lld",(long long)s->stx_mtime.tv_sec);snprintf(expected_nanos,sizeof(expected_nanos),"%u",s->stx_mtime.tv_nsec);return !strcmp(size,expected_size)&&!strcmp(seconds,expected_seconds)&&!strcmp(nanos,expected_nanos);}
static int open_bound(struct storage_fs *fs,const char *path,struct json_object *proof,int flags){if(!rx_relative(path,1))return -1;int fd=dup(fs->root);if(fd<0)return -1;struct statx st;if(rx_stat_fd(fd,&st)||!proof_matches(proof,"",&st))goto fail;char copy[4096],prefix[4096]="";strcpy(copy,path);char *save=NULL,*part=strtok_r(copy,"/",&save);while(part){char *next=strtok_r(NULL,"/",&save);if(*prefix)strcat(prefix,"/");strcat(prefix,part);int child=openat(fd,part,(next?O_RDONLY|O_DIRECTORY:flags)|O_NOFOLLOW|O_CLOEXEC);if(child<0)goto fail;close(fd);fd=child;if(rx_stat_fd(fd,&st)||st.stx_dev_major!=fs->root_stat.stx_dev_major||st.stx_dev_minor!=fs->root_stat.stx_dev_minor||!proof_matches(proof,prefix,&st))goto fail;part=next;}return fd;fail:close(fd);return -1;}
static int bound_parent(struct storage_fs *fs,const char *path,struct json_object *proof,char name[256]){char parent[4096];strcpy(parent,path);char *slash=strrchr(parent,'/');if(slash){strcpy(name,slash+1);*slash=0;}else{strcpy(name,parent);*parent=0;}return open_bound(fs,parent,proof,O_RDONLY|O_DIRECTORY);}
static int ack(struct storage_context *c,struct json_object *event,int request,int result,struct json_object **proof){if(!rx_parent_alive(c)||rx_emit(result,event))return -1;struct json_object *a=rx_read_json(request,RX_COMMAND_MAX,1);if(!a)return -1;struct json_object *owner=NULL,*p=NULL;const char *seq=rx_string(event,"sequence",20),*as=rx_string(a,"sequence",20),*kind=rx_string(a,"event",8);int good=kind&&!strcmp(kind,"ack")&&seq&&as&&!strcmp(seq,as)&&json_object_object_get_ex(a,"execution",&owner)&&json_object_equal(owner,c->owner)&&json_object_object_get_ex(a,"proof",&p)&&json_object_is_type(p,json_type_object)&&rx_parent_alive(c);const char *operation=rx_string(event,"operation",24),*path=rx_string(event,"path",4095),*phase=rx_string(event,"event",8),*to=rx_string(event,"to",4095);const char *ack_operation=rx_string(a,"operation",24),*ack_path=rx_string(a,"path",4095),*ack_phase=rx_string(a,"phase",8),*ack_to=rx_string(a,"to",4095);good=good&&operation&&path&&phase&&ack_operation&&ack_path&&ack_phase&&!strcmp(operation,ack_operation)&&!strcmp(path,ack_path)&&!strcmp(phase,ack_phase)&&((!to&&!ack_to)||(to&&ack_to&&!strcmp(to,ack_to)));if(good)*proof=json_object_get(p);json_object_put(a);return good?0:-1;}
static struct json_object *event_for(struct storage_context *c,const char *phase,const char *op,const char *path,const char *to,uint64_t seq){struct json_object *o=json_object_new_object();char number[21];snprintf(number,sizeof(number),"%llu",(unsigned long long)seq);json_object_object_add(o,"event",json_object_new_string(phase));json_object_object_add(o,"operation",json_object_new_string(op));json_object_object_add(o,"path",json_object_new_string(path));if(to&&*to)json_object_object_add(o,"to",json_object_new_string(to));json_object_object_add(o,"sequence",json_object_new_string(number));json_object_object_add(o,"execution",json_object_get(c->owner));return o;}
static int stream_progress(struct storage_fs *fs,const char *stage,uint64_t bytes){struct json_object *event=json_object_new_object();char count[21];snprintf(count,sizeof(count),"%llu",(unsigned long long)bytes);json_object_object_add(event,"event",json_object_new_string("progress"));json_object_object_add(event,"stage",json_object_new_string(stage));json_object_object_add(event,"bytes",json_object_new_string(count));int rc=rx_emit(fs->result,event);json_object_put(event);return rc;}

static int64_t monotonic_ms(void) {
    struct timespec stamp;
    if (clock_gettime(CLOCK_MONOTONIC, &stamp)) return -1;
    return (int64_t)stamp.tv_sec * 1000 + stamp.tv_nsec / 1000000;
}

static int stream_progress_if_due(struct storage_fs *fs, const char *stage,
                                  uint64_t bytes, int64_t *last_progress) {
    int64_t now = monotonic_ms();
    if (now < 0) return -1;
    if (now - *last_progress < 1000) return 0;
    if (stream_progress(fs, stage, bytes)) return -1;
    *last_progress = now;
    return 0;
}

/* Only the local output pipe may be backpressured here. Do not send keepalive
 * events during a remote read or while waiting for a checkpoint ACK. */
static int write_read_output(struct storage_fs *fs,int data,const unsigned char *buffer,
                             size_t length,uint64_t count,int64_t *last_progress) {
    const int progress_ms=10000, stalled_ms=300000;
    int64_t stalled_since=-1, next_progress=-1;
    while(length){
        ssize_t n=write(data,buffer,length);
        if(n>0){
            count+=(uint64_t)n;
            buffer+=n;
            length-=(size_t)n;
            stalled_since=-1;
            if(!length)return 0;
        }else if(n==0|| (errno!=EAGAIN&&errno!=EWOULDBLOCK&&errno!=EINTR)){
            return -1;
        }
        if(!rx_parent_alive(fs->context))return -1;
        int64_t now=monotonic_ms();
        if(now<0)return -1;
        if(stalled_since<0)stalled_since=now;
        if(next_progress<0)next_progress=now+progress_ms;
        int64_t until_stalled=stalled_since+stalled_ms-now;
        if(until_stalled<=0)return -1;
        if(now>=next_progress){
            if(stream_progress(fs,"read",count))return -1;
            *last_progress=now;
            next_progress=now+progress_ms;
        }
        int64_t until_progress=next_progress-now;
        int timeout=(int)(until_progress<until_stalled?until_progress:until_stalled);
        struct pollfd output={.fd=data,.events=POLLOUT};
        int ready=poll(&output,1,timeout);
        if((ready<0&&errno!=EINTR)||(ready>0&&(output.revents&(POLLERR|POLLHUP|POLLNVAL))))return -1;
    }
    return 0;
}

static int stream_file(struct storage_fs *fs, int fd, int data, int writing,
                       int digest_required, uint64_t limit, struct json_object *proof, const char *path,
                       struct json_object **details) {
    unsigned char buffer[RX_DATA_MAX], digest[EVP_MAX_MD_SIZE];
    unsigned length = 0;
    uint64_t count = 0;
    struct statx before, after;
    if (rx_stat_fd(fd, &before) || !S_ISREG(before.stx_mode)) return -1;
    if (!writing) {
        /* The forwarder reads the size approved by this intent. A new stat
         * must not silently replace that bound after open_bound validated it. */
        if (!proof_matches(proof, path, &before)) return -1;
        int flags = fcntl(data, F_GETFL);
        if (flags < 0 || fcntl(data, F_SETFL, flags | O_NONBLOCK)) return -1;
        (void)posix_fadvise(fd, 0, 0, POSIX_FADV_SEQUENTIAL);
    }
    int64_t last_progress = monotonic_ms();
    if (last_progress < 0) return -1;
    EVP_MD_CTX *hash = NULL;
    if (digest_required) {
        hash = EVP_MD_CTX_new();
        if (!hash || EVP_DigestInit_ex(hash, EVP_sha256(), NULL) != 1) {
            EVP_MD_CTX_free(hash);
            return -1;
        }
    }
    int rc = -1;
    for (;;) {
        if (!rx_parent_alive(fs->context)) goto out;
        size_t want = sizeof(buffer);
        if (!writing) {
            if (count == before.stx_size) break;
            if (before.stx_size - count < want) want = (size_t)(before.stx_size - count);
        } else if (limit && limit - count < want) {
            want = (size_t)(limit - count);
        }
        if (!want) break;
        ssize_t n = read(writing ? data : fd, buffer, want);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 || (!writing && !n)) goto out;
        if (!n) break;
        if (UINT64_MAX - count < (uint64_t)n || count + (uint64_t)n > INT64_MAX) goto out;
        if ((writing ? rx_write_all(fd, buffer, (size_t)n) :
                       write_read_output(fs, data, buffer, (size_t)n, count, &last_progress)) ||
            (hash && EVP_DigestUpdate(hash, buffer, (size_t)n) != 1)) goto out;
        count += (uint64_t)n;
        if (stream_progress_if_due(fs, writing ? "write" : "read", count, &last_progress)) goto out;
    }
    if (writing && fsync(fd)) goto out;
    if (rx_stat_fd(fd, &after) || (!writing && !same_runtime(&before, &after)) ||
        after.stx_size != count) goto out;
    if (hash && (EVP_DigestFinal_ex(hash, digest, &length) != 1 || length != 32)) goto out;
    if (writing) {
        unsigned char verified[EVP_MAX_MD_SIZE];
        unsigned verified_length = 0;
        uint64_t readback = 0;
        struct statx sealed = after;
        if (lseek(fd, 0, SEEK_SET) < 0 || EVP_DigestInit_ex(hash, EVP_sha256(), NULL) != 1) goto out;
        while (readback < count) {
            size_t want = count - readback < sizeof(buffer) ? (size_t)(count - readback) : sizeof(buffer);
            ssize_t n = read(fd, buffer, want);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0 || EVP_DigestUpdate(hash, buffer, (size_t)n) != 1) goto out;
            readback += (uint64_t)n;
            if (stream_progress_if_due(fs, "readback", readback, &last_progress)) goto out;
        }
        if (EVP_DigestFinal_ex(hash, verified, &verified_length) != 1 || verified_length != 32 ||
            memcmp(digest, verified, 32) || rx_stat_fd(fd, &after) || !same_runtime(&sealed, &after)) goto out;
    }
    *details = rx_node_json(&after);
    if (hash) {
        char hex[65];
        for (unsigned i = 0; i < 32; i++) snprintf(hex + 2*i, 3, "%02x", digest[i]);
        json_object_object_add(*details, "sha256", json_object_new_string(hex));
    }
    rc = 0;
out:
    EVP_MD_CTX_free(hash);
    return rc;
}
int rx_command(struct storage_fs *fs,struct json_object *command,int request,int data,int result){fs->result=result;const char *op=rx_string(command,"operation",24),*path=rx_string(command,"path",4095),*to=rx_string(command,"to",4095);struct json_object *owner=NULL,*proof=NULL;uint64_t seq;if(!op||!path||rx_sequence(command,&seq)||seq>=UINT64_MAX-2||fs->last_sequence==UINT64_MAX||seq!=fs->last_sequence+1||!json_object_object_get_ex(command,"execution",&owner)||!json_object_equal(owner,fs->context->owner))return -1;int mutate=!strcmp(op,"write")||!strcmp(op,"mkdir-owned")||!strcmp(op,"rename-owned")||!strcmp(op,"remove-owned");if(!path_allowed(fs->context,path,mutate)||(to&&!path_allowed(fs->context,to,mutate)))return -1;
    int skip_read_digest = 0;
    struct json_object *skip = NULL;
    if (json_object_object_get_ex(command, "skipReadDigest", &skip)) {
        if (!json_object_is_type(skip, json_type_boolean)) return -1;
        skip_read_digest = json_object_get_boolean(skip);
        if (skip_read_digest) {
            const char *task_type = rx_string(owner, "taskType", 7);
            struct json_object *storage_only = NULL;
            if (strcmp(op, "read") || !task_type || strcmp(task_type, "deploy") ||
                (fs->context->json && json_object_object_get_ex(fs->context->json, "storageOnly", &storage_only) &&
                 json_object_get_boolean(storage_only))) return -1;
        }
    }
    struct json_object *event=event_for(fs->context,"intent",op,path,to,seq),*details=NULL;if(ack(fs->context,event,request,result,&proof)){json_object_put(event);return -1;}json_object_put(event);int fd=-1,parent=-1,rc=-1;char name[256];struct statx before,after;
    if(!strcmp(op,"stat")||!strcmp(op,"list")||!strcmp(op,"read")||!strcmp(op,"seal")){fd=open_bound(fs,path,proof,O_RDONLY);if(fd<0||rx_stat_fd(fd,&before))goto out;details=rx_node_json(&before);if(!strcmp(op,"list")){if(!S_ISDIR(before.stx_mode))goto out;int dupfd=dup(fd);if(dupfd<0)goto out;DIR *dir=fdopendir(dupfd);if(!dir){close(dupfd);goto out;}struct json_object *names=json_object_new_array();struct dirent *entry;unsigned count=0;int list_error=0;for(;;){errno=0;entry=readdir(dir);if(!entry){list_error=errno!=0;break;}if(!strcmp(entry->d_name,".")||!strcmp(entry->d_name,".."))continue;if(++count>4096||!rx_relative(entry->d_name,0)||strchr(entry->d_name,'/')){closedir(dir);json_object_put(names);goto out;}json_object_array_add(names,json_object_new_string(entry->d_name));}if(closedir(dir))list_error=1;if(list_error){json_object_put(names);goto out;}json_object_object_add(details,"names",names);}else if(!strcmp(op,"read")){if(fs->context->data_write)goto out;json_object_put(details);details=NULL;if(stream_file(fs,fd,data,0,!skip_read_digest,0,proof,path,&details))goto out;}if(rx_stat_fd(fd,&after)||(!strcmp(op,"list")&&!same_runtime(&before,&after)))goto out;rc=0;
    }else if(!strcmp(op,"mkdir-owned")||!strcmp(op,"write")){parent=bound_parent(fs,path,proof,name);if(parent<0)goto out;struct json_object *exists=NULL;char key[65];if(proof_key(path,key))goto out;if(json_object_object_get_ex(proof,key,&exists)){if(strcmp(op,"mkdir-owned"))goto out;fd=open_bound(fs,path,proof,O_RDONLY|O_DIRECTORY);if(fd<0||rx_stat_fd(fd,&after))goto out;details=rx_node_json(&after);json_object_object_add(details,"created",json_object_new_boolean(0));rc=0;}else{if(!strcmp(op,"mkdir-owned")){if(mkdirat(parent,name,0700))goto out;fd=openat(parent,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);if(fd<0||rx_stat_fd(fd,&after))goto out;details=rx_node_json(&after);json_object_object_add(details,"created",json_object_new_boolean(1));rc=0;}else{if(!fs->context->data_write)goto out;uint64_t limit=0;const char *length_mode=rx_string(command,"lengthMode",6);uint64_t expected_size=0;if(!length_mode||(strcmp(length_mode,"fixed")&&strcmp(length_mode,"stream")))goto out;if(!strcmp(length_mode,"fixed")){const char *expected=rx_string(command,"expectedSize",20);if(!expected||!*expected)goto out;for(const char *q=expected;*q;q++)if(*q<'0'||*q>'9')goto out;char *end;errno=0;expected_size=strtoull(expected,&end,10);if(errno||*end||expected_size>INT64_MAX)goto out;}fd=openat(parent,name,O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600);if(fd<0||rx_stat_fd(fd,&after))goto out;struct json_object *created_event=event_for(fs->context,"created",op,path,to,seq+1),*created_proof=NULL,*created_node=rx_node_json(&after);json_object_object_add(created_node,"created",json_object_new_boolean(1));json_object_object_add(created_event,"node",created_node);int created_rc=ack(fs->context,created_event,request,result,&created_proof);json_object_put(created_event);if(created_proof)json_object_put(created_proof);if(created_rc)goto out;if(!strcmp(length_mode,"fixed"))limit=expected_size+1;if(stream_file(fs,fd,data,1,1,limit,NULL,NULL,&details))goto out;if(!strcmp(length_mode,"fixed")){struct statx sealed;if(rx_stat_fd(fd,&sealed)||sealed.stx_size!=expected_size)goto out;}rc=0;}}
    }else if(!strcmp(op,"rename-owned")||!strcmp(op,"remove-owned")){fd=open_bound(fs,path,proof,O_RDONLY);if(fd<0||rx_stat_fd(fd,&before))goto out;close(fd);fd=-1;parent=bound_parent(fs,path,proof,name);if(parent<0)goto out;if(!strcmp(op,"remove-owned")){if(unlinkat(parent,name,S_ISDIR(before.stx_mode)?AT_REMOVEDIR:0))goto out;details=rx_node_json(&before);json_object_object_add(details,"removed",json_object_new_boolean(1));rc=0;}else{char dest[256];if(!to)goto out;int target=bound_parent(fs,to,proof,dest);if(target<0)goto out;struct statx other;if(!statx(target,dest,AT_SYMLINK_NOFOLLOW,STATX_INO,&other)||errno!=ENOENT){close(target);goto out;}int renamed=(int)syscall(SYS_renameat2,parent,name,target,dest,RENAME_NOREPLACE);if(renamed&&(errno==EINVAL||errno==EOPNOTSUPP||errno==ENOSYS)){struct json_object *allow=NULL;if(!json_object_object_get_ex(proof,"controlledRename",&allow)||!json_object_is_type(allow,json_type_boolean)||!json_object_get_boolean(allow)){close(target);goto out;}int verify=open_bound(fs,path,proof,O_RDONLY);if(verify<0||rx_stat_fd(verify,&after)||!same_runtime(&before,&after)){if(verify>=0)close(verify);close(target);goto out;}close(verify);if(!statx(target,dest,AT_SYMLINK_NOFOLLOW,STATX_INO,&other)||errno!=ENOENT){close(target);goto out;}renamed=renameat(parent,name,target,dest);}if(renamed){close(target);goto out;}fd=openat(target,dest,O_RDONLY|O_NOFOLLOW|O_CLOEXEC);close(target);if(fd<0||rx_stat_fd(fd,&after)||after.stx_ino!=before.stx_ino||after.stx_dev_major!=before.stx_dev_major||after.stx_dev_minor!=before.stx_dev_minor)goto out;details=rx_node_json(&after);rc=0;}}
out:if(fd>=0&&close(fd))rc=-1;if(parent>=0&&close(parent))rc=-1;json_object_put(proof);if(rc){if(details)json_object_put(details);return -1;}if(!strcmp(op,"write")){const char *size=rx_string(details,"size",20);if(!size){json_object_put(details);return -1;}}uint64_t result_sequence=seq+(!strcmp(op,"write")?2:1);event=event_for(fs->context,"result",op,path,to,result_sequence);json_object_object_add(event,"node",details);proof=NULL;rc=ack(fs->context,event,request,result,&proof);if(proof)json_object_put(proof);json_object_put(event);if(!rc)fs->last_sequence=result_sequence;return rc;}
