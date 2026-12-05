# -*- coding: utf-8 -*-
import json,urllib.request,time,base64,uuid
UNAME='v2user'+str(int(time.time())%100000)
import os
B=os.environ.get('BASE','http://127.0.0.1:18680')
def post(path,body,token=None,extra=None):
    req=urllib.request.Request(B+path,data=json.dumps(body).encode(),method='POST')
    req.add_header('Content-Type','application/json')
    if token: req.add_header('Authorization','Bearer '+token)
    if extra:
        for k,v in extra.items(): req.add_header(k,v)
    try:
        with urllib.request.urlopen(req) as r: return json.load(r)
    except urllib.error.HTTPError as e:
        try: return json.load(e)
        except: return {'code':e.code}
def upload(path,filename,content,token,object_type='default',content_type='text/plain'):
    """头像真链路用（2026-12-05 案卷 §4-2）：multipart 表单字段 objectType，与 runner/matrix_file 同形"""
    b='----e2e'+uuid.uuid4().hex
    ot=('--'+b+'\r\nContent-Disposition: form-data; name="objectType"\r\n\r\n'+object_type+'\r\n')
    head=('--'+b+'\r\nContent-Disposition: form-data; name="file"; filename="'+filename+'"\r\n'
          'Content-Type: '+content_type+'\r\n\r\n')
    body=head.encode()+(content if isinstance(content,bytes) else content.encode())+('\r\n'+ot+'--'+b+'--\r\n').encode()
    req=urllib.request.Request(B+path,data=body,method='POST')
    req.add_header('Content-Type','multipart/form-data; boundary='+b)
    req.add_header('Authorization','Bearer '+token)
    try:
        with urllib.request.urlopen(req) as r: return json.load(r)
    except urllib.error.HTTPError as e:
        try: return json.load(e)
        except: return {'code':e.code}
ok=0;bad=0
def check(name,cond,detail=''):
    global ok,bad
    if cond: ok+=1; print('PASS',name,detail)
    else: bad+=1; print('FAIL',name,detail)

sa=post('/sys/login',{'userName':'superAdmin','password':'123456'})['data']
t=sa['token']

# ---- 管理-状态族 ----
r=post('/sys/user/select',{'keywords':'u00'},t)
check('U1 select 3 条', r['code']==0 and len(r['data'])==3 and set(r['data'][0].keys())=={'label','value'}, str(r['data'])[:120])
r=post('/sys/user/save',{'userName':UNAME,'realName':'状态矩阵','mobilePhone':'13911112222'},t)
uid=r['data']; check('U0 save', r['code']==0)
r=post('/sys/user/locked',{'ids':[uid]},t)
check('U2 locked 200', r['code']==0)
r2=post('/sys/login',{'userName':UNAME,'password':'123456'})
check('U3 锁定后登录拒', r2['code']==99990401 and '锁定' in r2['msg'], str(r2))
r=post('/sys/user/unLocked',{'ids':[uid]},t)
check('U4 unLocked 200', r['code']==0)
r2=post('/sys/login',{'userName':UNAME,'password':'123456'})
check('U5 解锁后可登', r2['code']==0)
r=post('/sys/user/resetPassword',{'ids':[uid]},t)
check('U6 resetPassword 200', r['code']==0)
r2=post('/sys/login',{'userName':UNAME,'password':'123456'})
check('U7 重置后默认密码可登', r2['code']==0)

# ---- 个人中心族 ----
r=post('/sys/user/permCode',{},t)
check('U8 permCode 数组', r['code']==0 and isinstance(r['data'],list))
r=post('/sys/user/info',{},t)
check('U9 info 用户+角色+超管', r['code']==0 and r['data']['userName']=='superAdmin' and r['data']['superAdmin']==True and isinstance(r['data']['roleCodes'],list), str(r['data'])[:160])
r=post('/sys/user/updateInfo',{'realName':'超管改名','nickName':'昵称x','sex':1},t)
check('U10 updateInfo', r['code']==0)
r=post('/sys/user/info',{},t)
check('U11 info 回读新名', r['data']['realName']=='超管改名')
r=post('/sys/user/updateInfo',{'realName':'superAdmin'},t)  # 还原
r=post('/sys/user/updatePwd',{'password':'123456','newPassword':'abc12345'},t)
check('U12 updatePwd', r['code']==0)
r2=post('/sys/login',{'userName':'superAdmin','password':'abc12345'})
check('U13 新密可登', r2['code']==0)
r=post('/sys/user/updatePwd',{'password':'wrong','newPassword':'xyz98765'},t2 if False else r2['data']['token'])
check('U14 旧密错拒', r['code']==99990004, str(r))
t=post('/sys/login',{'userName':'superAdmin','password':'abc12345'})['data']['token']
r=post('/sys/user/updatePwd',{'password':'abc12345','newPassword':'123456'},t)  # 还原默认密码
check('U15 还原默认密码', r['code']==0)
PNG=base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==')
up=upload('/sys/fileInfo/upload','e2e_avatar_'+uuid.uuid4().hex[:8]+'.png',PNG,t,object_type='avatar',content_type='image/png')
ud=(up.get('data') or {}); av_url=ud.get('url'); av_id=ud.get('fileInfoId')
check('U15b 头像上传 code=0 + url 以 .png 结尾', up['code']==0 and isinstance(av_url,str) and av_url.lower().endswith('.png'), str(up)[:120])
r=post('/sys/user/updateAvatar',{'avatar':av_url},t)
check('U16 updateAvatar', r['code']==0, str(r)[:90])
r=post('/sys/user/info',{},t)
check('U17 info 回显上传 url', r['code']==0 and r['data']['avatar']==av_url, 'want=%s got=%s'%(av_url, (r.get('data') or {}).get('avatar')))
if av_id: post('/sys/fileInfo/remove',{'ids':[av_id]},t)

# ---- 在线用户族 ----
r=post('/sys/user/onlineUserList',{},t)
d=r['data']
me=[x for x in d if x['userName']=='superAdmin']
check('U18 onlineUserList 有数据', r['code']==0 and len(d)>=1 and len(me)==1, 'rows=%d'%len(d))
if me:
    m=me[0]
    tok=m['tokenList'][0]
    check('U19 本人 token 明文+ip/ua（token 级+顶层）', tok['tokenValue']==t and tok['isCurrentUser']==True and tok['loginIp']!='' and m['tokenValue']==t and m['loginIp']!='', 'ip=%s ua=%s'%(tok['loginIp'][:12],tok['loginBrowser'][:16]))
    check('U20 token 级字段形状（goframe 契约）', set(tok.keys())=={'tokenValue','isCurrentUser','loginTime','expireTime','loginIp','loginBrowser','superAdmin'}, str(sorted(tok.keys())))
    check('U21 顶层字段形状（goframe 契约）', set(m.keys())=={'id','userName','realName','superAdmin','isCurrentUser','loginTime','expireTime','tokenValue','loginIp','loginBrowser','tokenList'}, str(sorted(m.keys())))
r=post('/sys/user/onlineUserList',{'keywords':'u0010'},t)
check('U22 keywords 过滤', r['code']==0 and all(x['userName']=='u0010' for x in r['data']) if r['data'] else True, str(r['data'])[:100])
r=post('/sys/user/onlineDevice',{},t)
check('U23 onlineDevice 自身行', r['code']==0 and len(r['data'])>=1 and all(x['isCurrentUser'] for x in r['data'] if x['tokenValue']==t))
r=post('/sys/user/info',{},'garbage-token')
check('U24 无效 token 99990403', r['code']==99990403)

# 自清理（本套新建用户；不清理会霸占分页首页，殃及别的套件的分页断言）
post('/sys/user/remove',{'ids':[uid]},t)
print('OK %d FAIL %d'%(ok,bad))
