# -*- coding: utf-8 -*-
# 口令安全（密码策略，默认关闭）黑盒矩阵 —— 纯 HTTP（Python 标准库零依赖）。
# 前置：服务已起、库含 add_pwd_policy 升级件（三列/历史表/两行种子）。
# 覆盖：关闭态基线、salt 轮换（经历史比对行为证明）、强制改密与 7 白名单、弱密/默认密码
# 10041025、历史 10041026 与 historyCount=0、失败锁定 10041027/unLocked/超管豁免/failLimit=0、
# 登录开关 10041028 与豁免账号/角色/超管、非法 JSON/非对象配置降级、refresh 轮转保留/清除标记、
# 超管不可重置、关闭回基线。DB 驱动的有效期/提醒/到期自动解锁/三列清空在隔离库专项脚本验证。
import json,urllib.request,time
import os
B=os.environ.get('BASE','http://127.0.0.1:18680')
def post(path,body,token=None):
    req=urllib.request.Request(B+path,data=json.dumps(body).encode(),method='POST')
    req.add_header('Content-Type','application/json')
    if token: req.add_header('Authorization','Bearer '+token)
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

SEED_CFG=json.dumps({"strengthEnabled":True,"minLength":8,"requiredClasses":3,"maxRepeat":5,
    "forbidUsername":True,"maxAgeDays":90,"warnDays":7,"historyCount":1,"failLimit":5,
    "lockMinutes":30,"loginPwdEnabled":True,"loginPwdExemptAccounts":[],"loginPwdExemptRoles":[]},
    separators=(',',':'))

def cfg_rows(t):
    r=post('/sys/config/page',{'pageNum':1,'pageSize':100},t)
    if r['code']!=0: return {}
    return {str(x['code']):x for x in r['data']['rows']}
def upd_cfg(row,content,t):
    return post('/sys/config/update',{'id':row['id'],'name':row['name'],'code':row['code'],
        'groupCode':row.get('groupCode') or 'default','content':content,
        'isSys':row.get('isSys'),'enabled':row.get('enabled'),'remark':row.get('remark') or ''},t)
def set_cfg(code,content,t):
    r=cfg_rows(t)
    check('cfg 行 '+code, code in r, str(r.get(code)))
    if code in r: upd_cfg(r[code],content,t)

sa=post('/sys/login',{'userName':'superAdmin','password':'123456'})
check('S0 超管登录', sa['code']==0, str(sa.get('code')))
t=sa['data']['token']
rows=cfg_rows(t)
# 自愈：历史残留 PWD_ENABLED=true 先关掉，防连坐其它套件
if rows.get('PWD_ENABLED',{}).get('content','false').strip().lower()!='false':
    upd_cfg(rows['PWD_ENABLED'],'false',t)
    rows=cfg_rows(t)
check('T0a 种子 PWD_ENABLED=false', rows.get('PWD_ENABLED',{}).get('content','').strip().lower()=='false', str(rows.get('PWD_ENABLED',{}).get('content')))
seed=rows.get('PWD_CONFIG',{})
try:
    sd=json.loads(seed.get('content',''))
    check('T0b 种子 PWD_CONFIG 13 字段', isinstance(sd,dict) and set(sd)>={
        'strengthEnabled','minLength','requiredClasses','maxRepeat','forbidUsername','maxAgeDays',
        'warnDays','historyCount','failLimit','lockMinutes','loginPwdEnabled',
        'loginPwdExemptAccounts','loginPwdExemptRoles'}, str(sd)[:120])
except Exception as e:
    check('T0b 种子 PWD_CONFIG 13 字段', False, str(e))

UN='pwdp'+str(int(time.time())%1000000)
uid=post('/sys/user/save',{'userName':UN,'realName':'口令安全矩阵','mobilePhone':'13900003333'},t)['data']
check('T0c 建临时用户', uid is not None, str(uid))

def login(u,p):
    return post('/sys/login',{'userName':u,'password':p})

# ---- T1 关闭态基线 ----
r=login(UN,'123456'); d=r['data']
check('T1.1 关闭态默认密码可登', r['code']==0, str(r.get('code')))
check('T1.2 关闭态登录三字段 false/false/null', d.get('mustChangePwd') is False and d.get('pwdExpired') is False and d.get('warnExpire') is None, str(d))
tt=d['token']
info=post('/sys/user/info',{},tt)['data']
check('T1.3 关闭态 info 三字段 false/false/null', info.get('mustChangePwd') is False and info.get('pwdExpired') is False and info.get('warnExpire') is None, str(info))
r=post('/sys/user/onlineDevice',{},tt)
check('T1.4 关闭态业务接口不被拦', r['code'] not in (10041023,10041024), str(r.get('code')))
r=post('/sys/user/updatePwd',{'password':'123456','newPassword':'123456'},tt)
check('T1.5 新旧相同 10000004', r['code']==10000004, str(r))
r=post('/sys/user/updatePwd',{'password':'wrong','newPassword':'xYz@9871'},tt)
check('T1.6 旧密错 99990004（moon 现样，记账差异）', r['code']==99990004, str(r))
r=post('/sys/user/updatePwd',{'password':'123456','newPassword':'abc'},tt)
check('T1.7 关闭态仅长度闸 99990001', r['code']==99990001, str(r))
r=post('/sys/user/updatePwd',{'password':'123456','newPassword':'T1strong1!'},tt)
check('T1.8 关闭态强密改密 0', r['code']==0, str(r))
r=login(UN,'T1strong1!')
check('T1.9 新密可登、无标记', r['code']==0 and r['data'].get('mustChangePwd') is False, str(r.get('code')))
post('/sys/user/resetPassword',{'ids':[uid]},t)
r=login(UN,'123456')
check('T1.10 关闭态重置后默认密码可登', r['code']==0, str(r.get('code')))

try:
    # ---- T2 开启总开关：强制改密 + 白名单 ----
    test_cfg=json.loads(SEED_CFG); test_cfg['failLimit']=2; test_cfg['historyCount']=1
    upd_cfg(rows['PWD_CONFIG'],json.dumps(test_cfg,separators=(',',':')),t)
    upd_cfg(rows['PWD_ENABLED'],'true',t)
    r=login(UN,'123456'); d=r['data']
    check('T2.1 开启后默认密码登录 mustChangePwd=true', r['code']==0 and d.get('mustChangePwd') is True and d.get('pwdExpired') is False, str(d))
    tt=d['token']
    info=post('/sys/user/info',{},tt)['data']
    check('T2.2 info 白名单放行并带标记', info.get('mustChangePwd') is True, str(info)[:100])
    check('T2.3 permCode 白名单', post('/sys/user/permCode',{},tt)['code']==0)
    check('T2.4 updateInfo 白名单', post('/sys/user/updateInfo',{'realName':'口令安全矩阵'},tt)['code']==0)
    check('T2.5 updateAvatar 白名单', post('/sys/user/updateAvatar',{'avatar':'https://x/a.png'},tt)['code']==0)
    check('T2.6 getSm2PublicKey 放行', post('/sys/getSm2PublicKey',{},tt)['code']==0)
    r=post('/sys/user/page',{'pageNum':1,'pageSize':10},tt)
    check('T2.7 业务接口拦截 10041023', r['code']==10041023, str(r))
    r=post('/sys/user/onlineDevice',{},tt)
    check('T2.8 非白名单登录面接口拦截 10041023', r['code']==10041023, str(r))
    check('T2.9 logout 放行', post('/sys/logout',{},tt)['code']==0)

    # ---- T3 强度/默认密码/改密清标记 ----
    r=login(UN,'123456'); tt=r['data']['token']
    r=post('/sys/user/updatePwd',{'password':'123456','newPassword':'abc'},tt)
    check('T3.1 弱密 10041025 + 长度明细', r['code']==10041025 and '长度' in str(r.get('msg')), str(r))
    r=post('/sys/user/updatePwd',{'password':'123456','newPassword':'abcdefgh'},tt)
    check('T3.2 弱密 10041025 + 类别明细', r['code']==10041025 and '至少3种' in str(r.get('msg')), str(r))
    r=post('/sys/user/updatePwd',{'password':'123456','newPassword':'Aaaaaaa1!'},tt)
    check('T3.3 弱密 10041025 + 连续重复明细', r['code']==10041025 and '连续重复' in str(r.get('msg')), str(r))
    r=post('/sys/user/updatePwd',{'password':'123456','newPassword':'123456'},tt)
    check('T3.4 新旧相同优先于默认密码（10000004）', r['code']==10000004, str(r))
    r=post('/sys/user/updatePwd',{'password':'123456','newPassword':'Str0ng@Pass1'},tt)
    check('T3.5 强密改密 0', r['code']==0, str(r))
    info=post('/sys/user/info',{},tt)['data']
    check('T3.6 info 标记清除', info.get('mustChangePwd') is False and info.get('pwdExpired') is False, str(info)[:100])
    r=post('/sys/user/onlineDevice',{},tt)
    check('T3.7 拦截解除', r['code']==0, str(r.get('code')))

    # ---- T4 历史防重用（historyCount=1；行为同时证明 salt 轮换落库） ----
    r=post('/sys/user/updatePwd',{'password':'Str0ng@Pass1','newPassword':'Hist0ry@One1'},tt)
    check('T4.1 改密到 Hist0ry@One1', r['code']==0, str(r))
    r=post('/sys/user/updatePwd',{'password':'Hist0ry@One1','newPassword':'Str0ng@Pass1'},tt)
    check('T4.2 改回近期密码 10041026（历史盐比对）', r['code']==10041026, str(r))
    h0=json.loads(SEED_CFG); h0['historyCount']=0
    upd_cfg(rows['PWD_CONFIG'],json.dumps(h0,separators=(',',':')),t)
    r=post('/sys/user/updatePwd',{'password':'Hist0ry@One1','newPassword':'Str0ng@Pass1'},tt)
    check('T4.3 historyCount=0 跳过比对', r['code']==0, str(r))
    upd_cfg(rows['PWD_CONFIG'],json.dumps(test_cfg,separators=(',',':')),t)

    # ---- T5 失败临时锁定（failLimit=2） ----
    r=login(UN,'Wrong@Pass1'); check('T5.1 第 1 次错密 99990401（moon 现样）', r['code']==99990401, str(r.get('code')))
    r=login(UN,'Wrong@Pass1'); check('T5.2 第 2 次错密仍 99990401', r['code']==99990401, str(r.get('code')))
    r=login(UN,'Str0ng@Pass1')
    check('T5.3 达阈值后正确密码 10041027 + 分钟', r['code']==10041027 and '分钟' in str(r.get('msg')), str(r))
    r=post('/sys/user/unLocked',{'ids':[uid]},t)
    check('T5.4 unLocked 0', r['code']==0, str(r))
    r=login(UN,'Str0ng@Pass1')
    check('T5.5 解锁后可登且无标记', r['code']==0 and r['data'].get('mustChangePwd') is False, str(r.get('code')))
    # failLimit=0 不启用
    f0=json.loads(SEED_CFG); f0['failLimit']=0
    upd_cfg(rows['PWD_CONFIG'],json.dumps(f0,separators=(',',':')),t)
    login(UN,'Wrong@Pass1'); login(UN,'Wrong@Pass1')
    r=login(UN,'Str0ng@Pass1')
    check('T5.6 failLimit=0 不锁', r['code']==0, str(r.get('code')))
    upd_cfg(rows['PWD_CONFIG'],json.dumps(test_cfg,separators=(',',':')),t)
    # 超管豁免：失败计数但不锁
    login('superAdmin','Wrong@Pass1'); login('superAdmin','Wrong@Pass1')
    r=login('superAdmin','123456')
    check('T5.7 超管失败不锁', r['code']==0 and r['data'].get('mustChangePwd') is False, str(r.get('code')))

    # ---- T6 密码登录开关 ----
    off=json.loads(SEED_CFG); off['loginPwdEnabled']=False
    upd_cfg(rows['PWD_CONFIG'],json.dumps(off,separators=(',',':')),t)
    r=login(UN,'Str0ng@Pass1')
    check('T6.1 开关关普通用户 10041028', r['code']==10041028, str(r))
    r=login('superAdmin','123456')
    check('T6.2 开关关超管可登', r['code']==0, str(r.get('code')))
    ea=json.loads(SEED_CFG); ea['loginPwdEnabled']=False; ea['loginPwdExemptAccounts']=[UN]
    upd_cfg(rows['PWD_CONFIG'],json.dumps(ea,separators=(',',':')),t)
    r=login(UN,'Str0ng@Pass1')
    check('T6.3 豁免账号可登', r['code']==0, str(r.get('code')))
    roles=post('/sys/role/page',{'pageNum':1,'pageSize':10},t)
    role_code=None; role_id=None
    if roles['code']==0:
        for row in roles['data']['rows']:
            if row.get('code'):
                role_code=row['code']; role_id=row['id']; break
    if role_code:
        post('/sys/user/grantRole',{'userId':uid,'roleIdList':[role_id]},t)
        er=json.loads(SEED_CFG); er['loginPwdEnabled']=False; er['loginPwdExemptRoles']=[role_code]
        upd_cfg(rows['PWD_CONFIG'],json.dumps(er,separators=(',',':')),t)
        r=login(UN,'Str0ng@Pass1')
        check('T6.4 豁免角色可登', r['code']==0, str(r.get('code')))
        post('/sys/user/grantRole',{'userId':uid,'roleIdList':[]},t)
    else:
        check('T6.4 豁免角色可登', False, 'seed 无角色行，跳过')
    upd_cfg(rows['PWD_CONFIG'],json.dumps(test_cfg,separators=(',',':')),t)

    # ---- T7 非法配置降级 ----
    for bad_cfg in ('not json','[1,2]',''):
        upd_cfg(rows['PWD_CONFIG'],bad_cfg,t)
        r=login(UN,'Str0ng@Pass1')
        ok_bad = r['code']==0 and r['data'].get('mustChangePwd') is False
        if ok_bad:
            rp=post('/sys/user/onlineDevice',{},r['data']['token'])
            ok_bad = rp['code'] not in (10041023,10041024)
        check('T7.x 非法配置按未启用（%s）'%bad_cfg[:12], ok_bad, str(r.get('code')))
    upd_cfg(rows['PWD_CONFIG'],json.dumps(test_cfg,separators=(',',':')),t)

    # ---- T8 refresh 轮转保留/清除标记 ----
    post('/sys/user/resetPassword',{'ids':[uid]},t)
    r=login(UN,'123456'); tt=r['data']['token']
    r2=post('/sys/refreshToken',{'refreshToken':r['data']['refreshToken']})
    check('T8.1 轮转响应保留 mustChangePwd', r2['code']==0 and r2['data'].get('mustChangePwd') is True, str(r2['data']))
    r3=post('/sys/user/info',{},tt)
    check('T8.2 旧 access 已失效', r3['code']==99990403, str(r3.get('code')))
    tt=r2['data']['token']
    r=post('/sys/user/updatePwd',{'password':'123456','newPassword':'Str0ng@New1'},tt)
    check('T8.3 强密改密 0', r['code']==0, str(r))
    r=login(UN,'Str0ng@New1')
    check('T8.4 改密后登录无标记', r['code']==0 and r['data'].get('mustChangePwd') is False, str(r.get('code')))
    r2=post('/sys/refreshToken',{'refreshToken':r['data']['refreshToken']})
    check('T8.5 轮转响应清除标记 false/false/null', r2['code']==0 and r2['data'].get('mustChangePwd') is False and r2['data'].get('pwdExpired') is False and r2['data'].get('warnExpire') is None, str(r2['data']))

    # ---- T9 超管保护 + 关闭回基线 ----
    r=post('/sys/user/resetPassword',{'ids':[sa['data']['userId']]},t)
    r2=login('superAdmin','123456')
    check('T9.1 超管不可被重置（原密仍可登）', r['code']==0 and r2['code']==0, str(r2.get('code')))
    check('T9.2 开启态超管登录无标记', r2['code']==0 and r2['data'].get('mustChangePwd') is False and r2['data'].get('warnExpire') is None, str(r2['data']))
finally:
    try:
        upd_cfg(rows['PWD_ENABLED'],'false',t)
        upd_cfg(rows['PWD_CONFIG'],SEED_CFG,t)
    except Exception as e:
        print('NOTE restore cfg failed:',str(e)[:120])
    r=login(UN,'Str0ng@New1')
    check('T9.3 关闭后登录无标记、业务放行', r['code']==0 and r['data'].get('mustChangePwd') is False, str(r.get('code')))
    if r['code']==0:
        rp=post('/sys/user/onlineDevice',{},r['data']['token'])
        check('T9.4 关闭回基线业务不拦', rp['code'] not in (10041023,10041024), str(rp.get('code')))
    r=post('/sys/user/resetPassword',{'ids':[uid]},t)
    check('T9.5 关闭态重置回默认密码', r['code']==0, str(r))
    r=login(UN,'123456')
    check('T9.6 关闭态默认密码不强制改密', r['code']==0 and r['data'].get('mustChangePwd') is False, str(r['data']))
    r=post('/sys/user/remove',{'ids':[uid]},t)
    check('T9.7 清理临时用户', r['code']==0, str(r))

print('OK %d FAIL %d'%(ok,bad))
