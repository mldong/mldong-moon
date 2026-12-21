# -*- coding: utf-8 -*-
# 文件矩阵（~9 例）——upload multipart / getFileInfoByIds / remove / 负向；boot2 FileInfo 对齐
import base64,json,urllib.request,os,uuid
B=os.environ.get('BASE','http://127.0.0.1:18680')
def post_json(path,body,token=None):
    r=urllib.request.Request(B+path,data=json.dumps(body).encode(),method='POST')
    r.add_header('Content-Type','application/json')
    if token: r.add_header('Authorization','Bearer '+token)
    try:
        with urllib.request.urlopen(r) as resp: return json.load(resp)
    except urllib.error.HTTPError as e:
        try: return json.load(e)
        except: return {'code':e.code}
def upload(path,filename,content,token,object_type='default',content_type='text/plain'):
    """objectType 走**表单字段**（契约 UC-0601，runner 同形）；传 None ＝整个字段不发（回落分支）
    content 可传 str 或 bytes；content_type 供图片腿发真 image/png"""
    b='----e2e'+uuid.uuid4().hex
    ot=('--'+b+'\r\nContent-Disposition: form-data; name="objectType"\r\n\r\n'+object_type+'\r\n') if object_type is not None else ''
    head=('--'+b+'\r\nContent-Disposition: form-data; name="file"; filename="'+filename+'"\r\n'
          'Content-Type: '+content_type+'\r\n\r\n')
    body=head.encode()+(content if isinstance(content,bytes) else content.encode())+('\r\n'+ot+'--'+b+'--\r\n').encode()
    r=urllib.request.Request(B+path,data=body,method='POST')
    r.add_header('Content-Type','multipart/form-data; boundary='+b)
    r.add_header('Authorization','Bearer '+token)
    try:
        with urllib.request.urlopen(r) as resp: return json.load(resp)
    except urllib.error.HTTPError as e:
        try: return json.load(e)
        except: return {'code':e.code}
ROOT=os.path.dirname(os.path.dirname(os.path.abspath(__file__)))  # 服务与 e2e 同机：仓根下的 uploadfiles/
def upload_part_form(path,filename,content,part_number,file_info_id,token):
    """分片上传：multipart/form-data 同时带文件域与 partNumber/fileInfoId 文本域（boot2 @RequestParam 同形）"""
    b='----e2e'+uuid.uuid4().hex
    body=(('--'+b+'\r\nContent-Disposition: form-data; name="partNumber"\r\n\r\n'+str(part_number)+'\r\n'
          '--'+b+'\r\nContent-Disposition: form-data; name="fileInfoId"\r\n\r\n'+str(file_info_id)+'\r\n'
          '--'+b+'\r\nContent-Disposition: form-data; name="file"; filename="'+filename+'"\r\n'
          'Content-Type: application/octet-stream\r\n\r\n').encode()
          +content+('\r\n--'+b+'--\r\n').encode())
    r=urllib.request.Request(B+path,data=body,method='POST')
    r.add_header('Content-Type','multipart/form-data; boundary='+b)
    r.add_header('Authorization','Bearer '+token)
    try:
        with urllib.request.urlopen(r) as resp: return json.load(resp)
    except urllib.error.HTTPError as e:
        try: return json.load(e)
        except: return {'code':e.code}

def dl(path,body,token=None):
    """受控下载：回 (status, headers, bytes)——信封与文件流都要看得见，不能只 json.load"""
    r=urllib.request.Request(B+path,data=json.dumps(body).encode(),method='POST')
    r.add_header('Content-Type','application/json')
    if token: r.add_header('Authorization','Bearer '+token)
    try:
        with urllib.request.urlopen(r) as resp: return resp.status, dict(resp.headers), resp.read()
    except urllib.error.HTTPError as e: return e.code, dict(e.headers), e.read()
def dl_env(body,token=None):
    st,h,b=dl('/sys/fileInfo/download',body,token)
    try: return st,h,json.loads(b.decode('utf-8','replace'))
    except Exception: return st,h,{'code':None,'msg':'<非 JSON 体 %d 字节>'%len(b)}

def raw_get(path,token=None):
    """静态直链走 GET，且要看清真状态码/头/字节：案卷 2026-12-21 §4.2 明写静态面
    回真 HTTP 状态（404 就是 404），套 200 信封会让 <img> 把 JSON 当图片解"""
    r=urllib.request.Request(B+path,method='GET')
    if token: r.add_header('Authorization','Bearer '+token)
    try:
        with urllib.request.urlopen(r) as resp: return resp.status,dict(resp.headers),resp.read()
    except urllib.error.HTTPError as e: return e.code,dict(e.headers),e.read()

ok=0;bad=0
def check(name,cond,detail=''):
    global ok,bad
    if cond: ok+=1; print('PASS',name,detail)
    else: bad+=1; print('FAIL',name,detail)

t=post_json('/sys/login',{'userName':'superAdmin','password':'123456'})['data']['token']
FN='e2e_'+uuid.uuid4().hex[:8]+'.txt'
CONTENT='contract file content 测试内容'

# ── A. upload 契约（UC-0601）──
r=upload('/sys/fileInfo/upload',FN,CONTENT,t)
check('A1 upload code=0 + url/fileInfoId', r['code']==0 and isinstance(r['data'],dict) and 'url' in r['data'] and isinstance(r['data']['fileInfoId'],str), str(r)[:110])
fid=r['data']['fileInfoId'] if r['code']==0 else None
check('A2 url 形状 /uploadfiles/yyyyMM/', r['code']==0 and r['data']['url'].startswith('/uploadfiles/') and r['data']['url'].endswith('.txt'), str(r.get('data',{}).get('url')))
# 图片腿（2026-12-05 案卷 §4-1）：文本件证不了 ext/后缀/fullUrl，补一条真 image/png
PNG=base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==')
PFN='e2e_img_'+uuid.uuid4().hex[:8]+'.png'
r=upload('/sys/fileInfo/upload',PFN,PNG,t,object_type='avatar',content_type='image/png')
dim=(r.get('data') or {}); pid=dim.get('fileInfoId')
check('A3 图片 upload code=0 + fullUrl 非空', r['code']==0 and isinstance(dim.get('fullUrl'),str) and dim['fullUrl'].strip()!='' and isinstance(pid,str), str(r)[:120])
r=post_json('/sys/fileInfo/getFileInfoByIds',{'fileInfoIds':pid},t)
rows=r.get('data') if isinstance(r.get('data'),list) else []
row=rows[0] if rows else {}
check('A4 图片回读 url 以 .png 结尾', r['code']==0 and str(row.get('url','')).lower().endswith('.png'), str(row)[:120])
# Ant 形状每栈字段不一（moon 这份没有 ext/isImage，前端按扩展名自算）⇒ ext 走 detail 面硬断
r=post_json('/sys/fileInfo/detail',{'id':pid},t)
det=r.get('data') or {}
check('A4b detail ext=png 且 objectType=avatar', r['code']==0 and str(det.get('ext','')).lower()=='png' and det.get('objectType')=='avatar', str(det)[:120])
r=post_json('/sys/fileInfo/remove',{'ids':[pid]},t)
check('A5 清理图片测试件', r['code']==0, str(r)[:80])

# ── B. getFileInfoByIds 契约（UC-0602/0606）──
r=post_json('/sys/fileInfo/getFileInfoByIds',{'fileInfoIds':fid},t)
check('B1 回查单行 Ant 形状', r['code']==0 and isinstance(r['data'],list) and len(r['data'])==1 and all(k in r['data'][0] for k in ('id','uid','name','url','status')), str(r)[:140])
if r['code']==0 and r['data']:
    check('B2 原文件名保留 + status done', r['data'][0]['name']==FN and r['data'][0]['status']=='done', str(r['data'][0])[:110])
# 逗号多 id 批量
r2=upload('/sys/fileInfo/upload','e2e_b.txt','second',t)
fid2=r2['data']['fileInfoId'] if r2['code']==0 else None
r=post_json('/sys/fileInfo/getFileInfoByIds',{'fileInfoIds':fid+','+fid2},t)
check('B3 逗号串批量回查', r['code']==0 and len(r['data'])==2, str(r)[:110])
# 未知 id → 空表
r=post_json('/sys/fileInfo/getFileInfoByIds',{'fileInfoIds':'12345'},t)
check('B4 未知 id 空表', r['code']==0 and r['data']==[], str(r)[:80])

# ── C. remove（runner finally 同款）──
r=post_json('/sys/fileInfo/remove',{'ids':[int(fid),int(fid2)]},t)
check('C1 remove code=0', r['code']==0, str(r)[:80])
r=post_json('/sys/fileInfo/getFileInfoByIds',{'fileInfoIds':fid+','+fid2},t)
check('C2 删除后回查空', r['code']==0 and r['data']==[], str(r)[:80])
# 未登录 upload 99990403
r=upload('/sys/fileInfo/upload','x.txt','x','garbage')
check('C3 未登录 99990403', r['code']==99990403, str(r)[:80])

# ── D. 分片上传四件套（UC-0604/0605；本地盘合并）──
# 雪花 id 一律按**字符串**传：MoonBit 的 Json::Number 存 Float，
# 19 位 id 走数字字面量会掉精度（全局约定 §5 本就要求字符串）
P1=b'X'*1000
P2=b'Y'*500
MFN='e2e_mp_'+uuid.uuid4().hex[:8]+'.bin'
r=post_json('/sys/fileInfo/initiateMultipartUpload',{'size':len(P1)+len(P2),'originalFilename':MFN,
                                                    'contentType':'application/octet-stream','objectType':'default'},t)
d=r.get('data') or {}
check('D1 initiate 返回 fileInfoId(str)+uploadId(str)',
      r['code']==0 and isinstance(d.get('fileInfoId'),str) and isinstance(d.get('uploadId'),str) and len(d['uploadId'])>0, str(r)[:140])
mfid=d.get('fileInfoId')
check('D1b initiate 即写 url（契约 UC-0604）',
      str((post_json('/sys/fileInfo/detail',{'id':str(mfid)},t).get('data') or {}).get('url','')).startswith('/uploadfiles/'), str(r)[:120])
# **乱序上传**：先传第 2 片再传第 1 片 —— 合并必须按 partNumber，不按到达序（契约 UC-0605）
r=upload_part_form('/sys/fileInfo/uploadPart',MFN,P2,2,mfid,t)
check('D2 uploadPart 第 2 片（先到）', r['code']==0, str(r)[:110])
r=upload_part_form('/sys/fileInfo/uploadPart',MFN,P1,1,mfid,t)
check('D3 uploadPart 第 1 片（后到）', r['code']==0, str(r)[:110])
r=post_json('/sys/fileInfo/completeMultipartUpload',{'fileInfoId':mfid},t)
d=r.get('data') or {}
check('D4 complete 返回 url+fullUrl+fileInfoId',
      r['code']==0 and str(d.get('url','')).startswith('/uploadfiles/') and d.get('fullUrl')==d.get('url') and str(d.get('fileInfoId'))==str(mfid), str(r)[:150])
murl=d.get('url') or ''
r=post_json('/sys/fileInfo/detail',{'id':str(mfid)},t)
check('D5 合并后 detail.size=真实字节数 1500（不是声明值原样）',
      r['code']==0 and str((r.get('data') or {}).get('size'))=='1500', str(r)[:140])
disk=os.path.join(ROOT,'uploadfiles',murl.split('/uploadfiles/')[-1]) if murl else ''
try:
    blob=open(disk,'rb').read()
except Exception:
    blob=b''
check('D6 落盘内容=PART1+PART2（乱序上传仍按序号拼）', blob==P1+P2, 'disk=%s len=%s'%(disk,len(blob)))
r=post_json('/sys/fileInfo/getFileInfoByIds',{'fileInfoIds':mfid},t)
got=(r.get('data') or [{}])[0]
check('D7 分片文件 getFileInfoByIds 回显 name+status=done',
      r['code']==0 and got.get('name')==MFN and got.get('status')=='done', str(r)[:140])
# 台账形状：sys_file_info 无 upload_id 列，会话号与序号清单落 attr（boot2/fastapi 同策）
r=post_json('/sys/fileInfo/detail',{'id':str(mfid)},t)
attr=str((r.get('data') or {}).get('attr') or '')
# 清单按**到达序**记（先 2 后 1），排序发生在合并那一步——由 D6 的落盘内容证明
# 清单按**到达序**记（先 2 后 1），排序发生在合并那一步——由 D6 的落盘内容证明
import re as _re
m_parts=_re.search(r'"parts":"([0-9,]*)"', attr)
plist=sorted((m_parts.group(1).split(',') if m_parts else []))
check('D8 attr 带 uploadId 且序号清单不重复（到达序）',
      '"uploadId"' in attr and plist==['1','2'], attr[:120])
r=post_json('/sys/fileInfo/remove',{'ids':[str(mfid)]},t)
check('D9 合并结果可 remove', r['code']==0, str(r)[:80])

# abort 对照：initiate → 传 1 片 → abort → 台账与暂存都不留
ABN='e2e_abort_'+uuid.uuid4().hex[:8]+'.bin'
r=post_json('/sys/fileInfo/initiateMultipartUpload',{'size':10,'originalFilename':ABN,
                                                    'contentType':'application/octet-stream','objectType':'default'},t)
abid=(r.get('data') or {}).get('fileInfoId')
abup=(r.get('data') or {}).get('uploadId')
check('D10 abort 前置 initiate', r['code']==0 and abid and abup, str(r)[:90])
r=upload_part_form('/sys/fileInfo/uploadPart',ABN,b'Z'*10,1,abid,t)
check('D11 abort 前置 uploadPart', r['code']==0, str(r)[:90])
staged=os.path.join(ROOT,'uploadfiles','.multipart')
r=post_json('/sys/fileInfo/abortMultipartUpload',{'fileInfoId':abid},t)
check('D12 abort code=0', r['code']==0, str(r)[:90])
r=post_json('/sys/fileInfo/page',{'pageNum':1,'pageSize':500,'m_LIKE_originalFilename':ABN},t)
check('D13 abort 后台账行消失（契约"删除记录"）', r['code']==0 and (r.get('data') or {}).get('rows')==[], str(r)[:110])
r=post_json('/sys/fileInfo/abortMultipartUpload',{'fileInfoId':abid},t)
check('D14 abort 对已删行再取消＝业务失败非 0', r['code']!=0, str(r)[:90])
check('D15 取消后暂存目录已清（不留平台侧残留）',
      not os.path.isdir(os.path.join(staged,str(abup))),
      'staged=%s/%s 应已不存在'%(staged,abup))

# 负向：会话不存在 / 无分片就 complete
r=upload_part_form('/sys/fileInfo/uploadPart',MFN,b'x',1,'999999999999',t)
check('D16 uploadPart 打到不存在 fileInfoId → 非 0', r['code']!=0, str(r)[:90])
r=post_json('/sys/fileInfo/completeMultipartUpload',{'fileInfoId':999999999999},t)
check('D17 complete 打到不存在 fileInfoId → 非 0', r['code']!=0, str(r)[:90])
r3=post_json('/sys/fileInfo/initiateMultipartUpload',{'size':10,'originalFilename':'e2e_empty.bin','contentType':'application/octet-stream'},t)
e3=(r3.get('data') or {}).get('fileInfoId')
r=post_json('/sys/fileInfo/completeMultipartUpload',{'fileInfoId':e3},t)
check('D18 一片未传就 complete → 业务失败（"没有可合并的分片"）', r['code']!=0, str(r)[:110])
r=post_json('/sys/fileInfo/remove',{'ids':[str(e3)]},t)
check('D19 清理空会话台账行', r['code']==0, str(r)[:80])
# 未登录：四件套都要登录
r=post_json('/sys/fileInfo/initiateMultipartUpload',{'size':1,'originalFilename':'x.bin'},'garbage')
check('D20 未登录 initiate 99990403', r['code']==99990403, str(r)[:90])

# ── E. 受控下载（2026-12-04 案卷 §4：仅登录态 + 流式 + RFC 5987 中文名 + 统一失败出口）──
# 70000 字节 > 64KB 分块边界：只发首块的实现会在这里露出来（E2 逐字节比）
EFN='受控下载_e2e_'+uuid.uuid4().hex[:8]+'.txt'
EBIG='q'*70000
r=upload('/sys/fileInfo/upload',EFN,EBIG,t)
efid=(r.get('data') or {}).get('fileInfoId')
check('E1 下载前置 upload', r['code']==0 and isinstance(efid,str), str(r)[:90])
st,h,b=dl('/sys/fileInfo/download',{'fileInfoId':efid},t)
check('E2 fileInfoId 流式取回逐字节一致(70000)', st==200 and b.decode()==EBIG, 'st=%s len=%s'%(st,len(b)))
cd=h.get('Content-Disposition') or h.get('content-disposition') or ''
check('E3 Content-Disposition 带 filename*=UTF-8 中文名', "filename*=UTF-8''" in cd and '%E5%8F%97%E6%8E%A7' in cd, cd[:100])
check('E4 Content-Type 取台账值', (h.get('Content-Type') or h.get('content-type'))=='text/plain', str(h.get('Content-Type') or h.get('content-type')))
st,h,b=dl('/sys/fileInfo/download',{'fileInfoId':efid,'bizType':'e2e','bizId':'1'},t)
check('E5 bizType/bizId 透传不破流', b.decode()==EBIG, 'len=%s'%len(b))
key=r['data']['url'].split('/uploadfiles/')[-1]
st,h,b=dl('/sys/fileInfo/download',{'fileKey':key},t)
check('E6 fileKey 真键可取（与 upload 落盘同址）', st==200 and b.decode()==EBIG, 'key=%s len=%s'%(key,len(b)))
# 无 token：必须显式不带 Authorization 再发（已登录会话不等于这条通道免鉴权）
st,h,env=dl_env({'fileInfoId':efid})
check('E7 无 token 拒答 99990403（不回文件字节）', env['code']==99990403, 'st=%s %s'%(st,str(env)[:80]))
for label,keyv in [('E8 相对穿越','../../../../Windows/win.ini'),('E9 绝对路径','/Windows/win.ini')]:
    st,h,env=dl_env({'fileKey':keyv},t)
    check(label+' → 99999999/文件不存在', env['code']==99999999 and env['msg']=='文件不存在', str(env)[:90])
st,h,env=dl_env({'fileInfoId':'9'*18},t)
check('E10 假 id → 99999999/文件不存在', env['code']==99999999 and env['msg']=='文件不存在', str(env)[:90])
st,h,env=dl_env({},t)
check('E11 空参 → 99999999（二选一都不给）', env['code']==99999999, str(env)[:90])
r=post_json('/sys/fileInfo/remove',{'ids':[str(efid)]},t)
check('E12 清理下载测试文件', r['code']==0, str(r)[:80])

# ── F. objectType 写侧越界闸（契约 UC-0601/0604，2026-12-04 案卷 §9）──
# 与 E8/E9 同族、方向相反：那两条拦读侧从 fileKey 爬到 root 之外，这组拦写侧把
# 目录名/台账列直接交给调用方。判据三件：非法值 code=99999999 且 msg 点明 objectType、
# 零副作用（不建目录/不落盘/不写 sys_file_info 行）、合法值仍 code=0（阳性对照，
# 否则整组可以是"上传链路本身断了"式的假绿）。
OT_FN='e2e_ot_'+uuid.uuid4().hex[:8]+'.txt'
for label,ot in [('F1 相对穿越','../../../tmp/pwn'),('F2 中段穿越','a/../b'),
                 ('F3 大写','Avatar'),('F4 超长 33','a'*33)]:
    r=upload('/sys/fileInfo/upload',OT_FN,CONTENT,t,object_type=ot)
    msg=str(r.get('msg') or '').strip()
    check(label+' upload → 99999999 + msg 点明 objectType',
          r['code']==99999999 and bool(msg) and 'objectType' in msg, str(r)[:110])
# 四条非法上传同一个文件名：台账里查不到任何一行＝"不建行"（目录/落盘同批被拦在 svc 之前）
r=post_json('/sys/fileInfo/page',{'pageNum':1,'pageSize':500,'m_LIKE_originalFilename':OT_FN},t)
check('F5 非法 objectType 零副作用（sys_file_info 无行）',
      r['code']==0 and (r.get('data') or {}).get('rows')==[], str(r)[:110])
# 第二个写点：initiateMultipartUpload 的 objectType 走 JSON body，契约明写"不是同一个闸的复用"
r=post_json('/sys/fileInfo/initiateMultipartUpload',{'size':'10','originalFilename':OT_FN+'.bin',
                                                    'contentType':'text/plain','objectType':'doc/../../x'},t)
msg=str(r.get('msg') or '').strip()
check('F6 initiate 非法 objectType → 99999999 + msg 点明 objectType',
      r['code']==99999999 and bool(msg) and 'objectType' in msg, str(r)[:110])
r=post_json('/sys/fileInfo/page',{'pageNum':1,'pageSize':500,'m_LIKE_originalFilename':OT_FN+'.bin'},t)
check('F7 initiate 被拒不建行（契约"非法值 99999999 且不建行"）',
      r['code']==0 and (r.get('data') or {}).get('rows')==[], str(r)[:110])
# 阳性对照 + 边界归一后入库的是同一个串
r=upload('/sys/fileInfo/upload',OT_FN,CONTENT,t,object_type='avatar')
ofid=(r.get('data') or {}).get('fileInfoId')
check('F8 合法 avatar upload code=0（阳性对照）', r['code']==0 and isinstance(ofid,str), str(r)[:110])
r=post_json('/sys/fileInfo/detail',{'id':str(ofid)},t)
check('F9 台账 objectType=avatar', r['code']==0 and (r.get('data') or {}).get('objectType')=='avatar', str(r)[:110])
# 回落分支：字段缺失 / 全空白都算"没传"，走 default 而不是报错
r=upload('/sys/fileInfo/upload',OT_FN,CONTENT,t,object_type=None)
nfid=(r.get('data') or {}).get('fileInfoId')
check('F10 缺 objectType 回落 default 并 code=0', r['code']==0 and isinstance(nfid,str), str(r)[:110])
r=post_json('/sys/fileInfo/detail',{'id':str(nfid)},t)
check('F11 回落值落库为 default', r['code']==0 and (r.get('data') or {}).get('objectType')=='default', str(r)[:110])
r=upload('/sys/fileInfo/upload',OT_FN,CONTENT,t,object_type='   ')
wfid=(r.get('data') or {}).get('fileInfoId')
check('F12 全空白回落 default 并 code=0', r['code']==0 and isinstance(wfid,str), str(r)[:110])
r=post_json('/sys/fileInfo/remove',{'ids':[str(x) for x in (ofid,nfid,wfid) if x]},t)
check('F13 清理 F 组台账行', r['code']==0, str(r)[:80])

# ── G. 匿名静态直链 GET /uploadfiles/*rest（案卷 2026-12-21 §4.2 MoonBit 行，验收判据 5-5）──
# 这条通道是本栈唯一"不需要 token 就能取回字节"的口：既要证明它通（G2/G3/G11），
# 也要证明它只通"存在且合法"的键（G4~G10 一律真 404）。静态面不套 200 信封，
# 所以判据看 HTTP 状态而不是 body 的 code。
GFN='e2e_static_'+uuid.uuid4().hex[:8]+'.png'
r=upload('/sys/fileInfo/upload',GFN,PNG,t,object_type='site',content_type='image/png')
surl=(r.get('data') or {}).get('url') or ''
sfid=(r.get('data') or {}).get('fileInfoId')
check('G1 静态前置 upload(objectType=site) 出 /uploadfiles 直链',
      r['code']==0 and surl.startswith('/uploadfiles/') and surl.endswith('.png'), str(r)[:110])
st,h,b=raw_get(surl)
ct=h.get('Content-Type') or h.get('content-type') or ''
check('G2 无 token GET 直链 200 且逐字节一致', st==200 and b==PNG, 'st=%s len=%s'%(st,len(b)))
check('G3 Content-Type 按扩展名给 image/png', ct=='image/png', ct)
st,h,b=raw_get(surl,t)
check('G4 带 token 打同一条直链仍 200（豁免面不吃凭证）', st==200 and b==PNG, 'st=%s'%st)
sdir=surl.rsplit('/',1)[0] if '/' in surl else '/uploadfiles'
for label,p in [
    ('G5 只到前缀','/uploadfiles'),
    ('G6 目录段',sdir),
    ('G7 相对穿越',sdir+'/../../../../../../windows/win.ini'),
    ('G8 编码穿越',sdir+'/%2e%2e%2f%2e%2e%2fwindows/win.ini'),
    ('G9 双重编码穿越',sdir+'/%252e%252e%252fsecret.txt'),
    ('G10 反斜杠段',sdir+'%5c..%5cwin.ini'),
    ('G11 点开头私有段','/uploadfiles/.multipart/1850000000000000000/part_00001'),
    ('G12 尾斜杠空 rest','/uploadfiles/'),
    ('G13 不存在的键',sdir+'/9999999999999999999.png'),
]:
    st2,_,b2=raw_get(p)
    check(label+' → 真 404（不是 200 信封）', st2==404, 'st=%s body=%s'%(st2,str(b2)[:60]))
r=post_json('/sys/fileInfo/remove',{'ids':[str(sfid)]},t)
check('G14 清理静态测试件', r['code']==0, str(r)[:80])

print('OK %d FAIL %d'%(ok,bad))
