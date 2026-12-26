/* SPDX-License-Identifier: GPL-3.0-or-later
 * One-shot unprivileged SMB catalog. No argv, environment, URL or file contains a secret.
 * Input: three bounded NUL-terminated UTF-8 fields. Output: magic then NUL-terminated names.
 */
#include <sys/time.h>
#include <libsmbclient.h>
#include <arpa/inet.h>
#include <ctype.h>
#include <netdb.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

static char host[256], user[256], password[129];
static void wipe(void *p,size_t n){volatile unsigned char *b=p;while(n--)*b++=0;}
static int calls;
static void die(int code){ wipe(password,sizeof password); _exit(code); }
static void logdrop(void *p,int n,const char *s){(void)p;(void)n;(void)s;}
static void field(char *s,size_t n){ for(size_t i=0;i<n;i++){if(read(0,s+i,1)!=1)die(64);if(!s[i]){if(!i)die(64);return;}if((unsigned char)s[i]<32 || s[i]==127)die(64);}die(64); }
static int same(const char *a,const char *b){return a && b && !strcasecmp(a,b);}
static void auth(SMBCCTX *ctx,const char *srv,const char *share,char *wg,int nw,char *un,int nu,char *pw,int np){
 (void)ctx; if(!same(srv,host) || !same(share,"IPC$") || calls++ || strlen(user)>=(size_t)nu || strlen(password)>=(size_t)np || nw<2)die(70);
 strlcpy(wg,"WORKGROUP",nw);strlcpy(un,user,nu);strlcpy(pw,password,np);
}
static int validhost(const char *h){struct in6_addr a; if(inet_pton(AF_INET6,h,&a)==1)return 1;
 size_t n=strlen(h);if(n>253||!isalnum((unsigned char)h[0])||!isalnum((unsigned char)h[n-1]))return 0;
 for(size_t i=0;i<n;i++)if(!isalnum((unsigned char)h[i])&&h[i]!='.'&&h[i]!='-')return 0;return !strstr(h,"..");}
/* Select once, before authentication. Never strip an IPv6 zone and send to a different interface. */
static int select_address(const struct addrinfo *entry,char *dst,size_t size){
 for(;entry;entry=entry->ai_next){
  if(!entry->ai_addr || entry->ai_addr->sa_family!=entry->ai_family)continue;
  const void *bytes;
  if(entry->ai_family==AF_INET && entry->ai_addrlen>=sizeof(struct sockaddr_in)){
   bytes=&((const struct sockaddr_in *)entry->ai_addr)->sin_addr;
  }else if(entry->ai_family==AF_INET6 && entry->ai_addrlen>=sizeof(struct sockaddr_in6)){
   const struct sockaddr_in6 *v6=(const struct sockaddr_in6 *)entry->ai_addr;
   if(v6->sin6_scope_id || IN6_IS_ADDR_LINKLOCAL(&v6->sin6_addr))continue;
   bytes=&v6->sin6_addr;
  }else continue;
  if(inet_ntop(entry->ai_family,bytes,dst,(socklen_t)size))return 1;
 }
 return 0;
}
static void test_address_selection(void){
 struct sockaddr_in6 scoped={.sin6_family=AF_INET6,.sin6_scope_id=1};
 struct sockaddr_in ipv4={.sin_family=AF_INET};
 struct addrinfo second={.ai_family=AF_INET,.ai_addrlen=sizeof ipv4,.ai_addr=(struct sockaddr *)&ipv4};
 struct addrinfo first={.ai_family=AF_INET6,.ai_addrlen=sizeof scoped,.ai_addr=(struct sockaddr *)&scoped,.ai_next=&second};
 char result[INET6_ADDRSTRLEN];
 if(inet_pton(AF_INET6,"fe80::a",&scoped.sin6_addr)!=1 || inet_pton(AF_INET,"192.0.2.1",&ipv4.sin_addr)!=1 ||
    !select_address(&first,result,sizeof result) || strcmp(result,"192.0.2.1"))die(71);
 first.ai_next=NULL;
 if(select_address(&first,result,sizeof result))die(71);
 scoped.sin6_scope_id=0;
 if(select_address(&first,result,sizeof result))die(71);
 if(inet_pton(AF_INET6,"2001:db8::1",&scoped.sin6_addr)!=1 || !select_address(&first,result,sizeof result) || strcmp(result,"2001:db8::1"))die(71);
}
int main(int argc,char **argv){int selftest=argc==2 && !strcmp(argv[1],"--self-test");struct rlimit core={0,0};if((argc!=1&&!selftest)||geteuid()==0||geteuid()!=getuid()||setrlimit(RLIMIT_CORE,&core))die(64);
 struct stat st;if(!selftest && (fstat(0,&st)||!S_ISFIFO(st.st_mode)))die(64);alarm(20);
 int output=dup(1),none=open("/dev/null",O_RDWR);if(output<0||none<0||dup2(none,1)<0||dup2(none,2)<0)die(71);
 if(selftest){strlcpy(host,"127.0.0.1",sizeof host);strlcpy(user,"fixture",sizeof user);strlcpy(password,"synthetic",sizeof password);}else{
 field(host,sizeof host);field(user,sizeof user);field(password,sizeof password);char extra;if(read(0,&extra,1)!=0)die(64);}close(0);
 if(!validhost(host)||strpbrk(user,"%/@\\;:")||same(user,"guest")||same(user,"anonymous")||same(user,"anonymous logon"))die(64);
 /* Bind once to an address of the exact requested host. Never let server-root browsing interpret a short name as a workgroup/master browser. */
 struct addrinfo hint={0},*addresses=NULL;hint.ai_socktype=SOCK_STREAM;hint.ai_family=AF_UNSPEC;
 if(selftest)test_address_selection();
 if(getaddrinfo(host,NULL,&hint,&addresses)!=0||!addresses)die(73);
 int found=select_address(addresses,host,sizeof host);
 freeaddrinfo(addresses);if(!found)die(73);
 SMBCCTX *c=smbc_new_context();if(!c)die(71);smbc_setLogCallback(c,NULL,logdrop);smbc_setDebug(c,0);
 /* Discard inherited site/client preferences. This config has no credential data. */
 static const char cfg[]="[global]\nworkgroup = MTCATALOG\nclient signing = mandatory\nclient ipc signing = mandatory\nclient ntlmv2 auth = yes\nclient lanman auth = no\nclient plaintext auth = no\nname resolve order = host\nclient min protocol = SMB2_02\nclient ipc min protocol = SMB2_02\n";
 /* Regular, unlinked temporary file: Samba's config loader may use st_size or seek. Contains constants ONLY. */
 FILE *cf=tmpfile();if(!cf||fwrite(cfg,1,sizeof(cfg)-1,cf)!=sizeof(cfg)-1||fflush(cf)||fseek(cf,0,SEEK_SET))die(71);
 char cfpath[40];snprintf(cfpath,sizeof cfpath,"/dev/fd/%d",fileno(cf));if(smbc_setConfiguration(c,cfpath)!=0)die(71);fclose(cf);
 smbc_setUser(c,user);smbc_setPort(c,445);smbc_setTimeout(c,14000);smbc_setOptionUseCCache(c,0);smbc_setOptionUseNTHash(c,0);smbc_setOptionUseKerberos(c,0);smbc_setOptionFallbackAfterKerberos(c,0);smbc_setOptionNoAutoAnonymousLogin(c,1);
 /* REQUEST makes SMBC_server_internal pass SMB_SIGNING_REQUIRED even for SMB2. */
 smbc_setOptionSmbEncryptionLevel(c,SMBC_ENCRYPTLEVEL_REQUEST);
 if(!smbc_setOptionProtocols(c,"SMB2_02","SMB3"))die(71);
 smbc_setFunctionAuthDataWithContext(c,auth);smbc_setOptionUrlEncodeReaddirEntries(c,0);if(!smbc_init_context(c))die(71);
 if(!smbc_getWorkgroup(c)||strcmp(smbc_getWorkgroup(c),"MTCATALOG"))die(71); /* sentinel proves config bytes were consumed, not merely opened */
 if(selftest){char w[32],u[32],p[32];smbc_getFunctionAuthDataWithContext(c)(c,host,"IPC$",w,sizeof w,u,sizeof u,p,sizeof p);
 if(strcmp(u,user)||strcmp(p,password)||calls!=1||!smbc_getOptionNoAutoAnonymousLogin(c)||smbc_getOptionUseKerberos(c)||smbc_getOptionUseCCache(c)||smbc_getOptionSmbEncryptionLevel(c)!=SMBC_ENCRYPTLEVEL_REQUEST||smbc_getPort(c)!=445)die(71);
 wipe(p,sizeof p);smbc_free_context(c,1);wipe(password,sizeof password);dprintf(output,"PASS isolated Samba context/config/auth callback; no session opened\n");return 0;}
 char url[300];snprintf(url,sizeof url,strchr(host,':')?"smb://[%s]/":"smb://%s/",host);
 SMBCFILE *d=smbc_getFunctionOpendir(c)(c,url);if(!d){int e=errno;die(e==ETIMEDOUT?72:(e==ENETUNREACH||e==EHOSTUNREACH||e==ECONNREFUSED||e==ENETDOWN)?73:e==EACCES||e==EPERM?74:70);}if(calls!=1)die(70);
 unsigned char out[9000]="MTC1";size_t pos=5;unsigned total=0,disks=0;
 for(;;){errno=0;struct smbc_dirent *e=smbc_getFunctionReaddir(c)(c,d);if(!e){if(errno)die(70);break;}if(++total>2048)die(75);
 if(e->smbc_type==SMBC_PRINTER_SHARE||e->smbc_type==SMBC_COMMS_SHARE||e->smbc_type==SMBC_IPC_SHARE)continue;
 if(e->smbc_type!=SMBC_FILE_SHARE||!e->namelen||e->namelen>255||e->dirlen<offsetof(struct smbc_dirent,name)+e->namelen+1||strnlen(e->name,e->namelen+1)!=e->namelen)die(70);
 if(++disks>256||pos+e->namelen+1>sizeof out)die(75);memcpy(out+pos,e->name,e->namelen+1);pos+=e->namelen+1;
 }if(smbc_getFunctionClosedir(c)(c,d)!=0)die(70);smbc_free_context(c,1);wipe(password,sizeof password);
 while(pos){ssize_t n=write(output,out,pos);if(n<=0)die(71);pos-=(size_t)n;if(pos)memmove(out,out+n,pos);}return 0;
}
