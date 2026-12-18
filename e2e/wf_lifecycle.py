# -*- coding: utf-8 -*-
# jeeflow-moon 集成 · wf 生命周期冒烟（e2e 套件版）
# 链路：登录→设计保存→部署→getLastByName→发起（自动完成申请节点）→待办→审批→待办清零
# 断言注意：待办清零判定用"本流程实例的任务数"，库中可能有其他轮次的历史待办（buka 旧数据）。
# 造的数据带 moonsmoke4 前缀，结束自清（设计行 + 实例行保留供巡检，清 role/design 即可复跑）。
import json, os, time, urllib.request

B = os.environ.get('BASE', 'http://127.0.0.1:18680')
SUPER_ADMIN = '1567738052492341249'  # superAdmin（供数快照里的真实 sys_user id）
FLOW_NAME = 'moonsmoke4'
ok = bad = 0

def check(name, cond, detail=''):
    global ok, bad
    if cond:
        ok += 1
        print('PASS', name)
    else:
        bad += 1
        print('FAIL', name, str(detail)[:160])

def post(path, body, token=None):
    req = urllib.request.Request(B + path, data=json.dumps(body).encode(), method='POST')
    req.add_header('Content-Type', 'application/json')
    if token:
        req.add_header('Authorization', 'Bearer ' + token)
    with urllib.request.urlopen(req, timeout=15) as r:
        return json.load(r)

t = post('/sys/login', {'userName': 'superAdmin', 'password': '123456'})['data']['token']
check('W0 login', bool(t))

def wf(action, args):
    args = dict(args)
    args['operator'] = SUPER_ADMIN
    return post('/wf/' + action, args, t)

# ① 设计保存（snaker 四节点：start→apply(applicant)→task1(主管=superAdmin)→end）
flow = {
    "name": FLOW_NAME,
    "displayName": "moon wf 冒烟流程",
    "type": "approval",
    "instanceUrl": "/form/apply",
    "nodes": [
        {"id": "start", "type": "snaker:start", "x": 100, "y": 200,
         "properties": {"width": 50, "height": 50}, "text": {"value": "开始"}},
        {"id": "apply", "type": "snaker:task", "x": 200, "y": 200,
         "properties": {"width": 100, "height": 50, "form": "apply-form",
                        "assignee": "applicant", "taskType": 0, "performType": 0},
         "text": {"value": "发起申请"}},
        {"id": "task1", "type": "snaker:task", "x": 300, "y": 200,
         "properties": {"width": 100, "height": 50, "form": "audit-form",
                        "assignee": SUPER_ADMIN, "taskType": 0, "performType": 0},
         "text": {"value": "主管审批"}},
        {"id": "end", "type": "snaker:end", "x": 400, "y": 200,
         "properties": {"width": 50, "height": 50}, "text": {"value": "结束"}},
    ],
    # 连线用 edges/sourceNodeId/targetNodeId（引擎形状；paths/from/to 会被静默忽略 ⇒ 无连线不产任务）
    "edges": [
        {"id": "e0", "sourceNodeId": "start", "targetNodeId": "apply", "properties": {}},
        {"id": "e1", "sourceNodeId": "apply", "targetNodeId": "task1", "properties": {}},
        {"id": "e2", "sourceNodeId": "task1", "targetNodeId": "end", "properties": {}},
    ],
}
r = wf('processDesign/save', {'name': FLOW_NAME, 'displayName': flow['displayName'],
                              'type': 'approval', 'content': flow})
check('W1 design save', r.get('code') == 0, r)
did = (r.get('data') or {}).get('id')
check('W1b design id', bool(did) and did != '0', did)

# ② 部署 → 取 define
r = wf('processDesign/deploy', {'id': did})
check('W2 deploy', r.get('code') == 0, r)
r = wf('processDefine/getLastByName', {'processDefineName': FLOW_NAME})
check('W2b getLastByName', r.get('code') == 0, r)
data = r.get('data') or {}
rows = data.get('rows') if isinstance(data.get('rows'), list) else []
define_id = (rows[0].get('processDefineId') if rows else None) or data.get('id')
check('W2c define id', bool(define_id), define_id)

# ③ 发起（startAndExecute 自动完成申请节点）
r = wf('processInstance/startAndExecute', {'processDefineId': define_id,
                                           'f_nextNodeOperator': SUPER_ADMIN})
check('W3 start', r.get('code') == 0, r)
inst = (r.get('data') or {}).get('processInstanceId') if isinstance(r.get('data'), dict) else None
check('W3b instance id', bool(inst), inst)

# ④ 待办（主管节点 assignee=superAdmin，经 user_provider 供数快照解析）
r = wf('processTask/todoList', {'pageNum': 1, 'pageSize': 20})
allrows = (r.get('data') or {}).get('rows') or []
mine = [x for x in allrows if str(x.get('processInstanceId')) == str(inst)]
check('W4 todo has our task', r.get('code') == 0 and len(mine) == 1, (len(mine), len(allrows)))

# ⑤ 审批通过 → 实例应结束（本实例待办归零）
if mine:
    tid = mine[0].get('processTaskId') or mine[0].get('taskId') or mine[0].get('id')
    r = wf('processTask/execute', {'processTaskId': tid, 'approve': True,
                                   'f_nextNodeOperator': SUPER_ADMIN})
    check('W5 execute', r.get('code') == 0, r)
    r = wf('processTask/todoList', {'pageNum': 1, 'pageSize': 20})
    left = [x for x in ((r.get('data') or {}).get('rows') or [])
            if str(x.get('processInstanceId')) == str(inst)]
    check('W6 instance done', r.get('code') == 0 and len(left) == 0, left)
    # ⑦ 审批记录可查
    r = wf('processInstance/approvalRecord', {'id': inst})
    check('W7 approval record', r.get('code') == 0, r)
else:
    check('W5 execute', False, 'no task')

# ⑧ issues/146 缺口三集成侧落点：引擎事件 → async 监听器 → 站内信落库。
#    读回一律走框架自己的 /sys/message/page（biz_type 由 service 自动补 appCode 前缀 platform_，
#    直连 SQL 按 'wf_%' 过滤会查不到——本轮踩过：判据写错比功能没做更难发现）。
def wf_msgs(biz):
    r = post('/sys/message/page', {'pageNum': 1, 'pageSize': 20, 'bizType': 'platform_' + biz}, t)
    return ((r.get('data') or {}).get('rows') or []), r

task_rows, tr = wf_msgs('wf_task')
check('W8 wf 待办站内信落库且未读', len(task_rows) >= 1 and str(task_rows[0].get('isRead')) == '0', tr)
check('W9 wf 待办信发给参与者本人', all(
    str(x.get('receiverUserId')) == SUPER_ADMIN for x in task_rows), [x.get('receiverUserId') for x in task_rows])
inst_rows, ir = wf_msgs('wf_instance')
check('W10 wf 办结站内信落库（实例结束事件可达）', any(
    '已办结' in (x.get('title') or '') for x in inst_rows), ir)
# 自清：只删本套件读到的这些消息 id，别给共享库攒垃圾
del_ids = [str(x.get('id')) for x in (task_rows + inst_rows) if x.get('id')]
if del_ids:
    d = post('/sys/message/remove', {'ids': del_ids}, t)
    left, _ = wf_msgs('wf_task')
    # 只断“我们删的那几条不在了”：共享库里别人的待办信随时会进来，
    # “一条都不剩”这个写法会把环境噪声读成回归。
    gone = set(del_ids)
    still = [x for x in left if str(x.get('id')) in gone]
    check('W11 探针消息自清', d.get('code') == 0 and not still, still)

# ---- 非超管授权档（10-07/10-08 两轮前端走查各抓一条，回归闸）----
# 超管走 is_super_admin 豁免会把整段权限码链短路——前缀写错、放行清单漏一条，
# 全用 superAdmin 跑的 16 格照样绿。这几格换成两个普通账号：
#   u0010（role「manage」，现读 34 条 wf: 码）＝"授过的必须放行"；
#   wuhao（种子账号、零角色）＝"登录≠万能"，同时是分析页那两条统计 action 的正面证据。
# 期望值按引擎 DefaultActionPermissionProvider 同位映射算（放行 11 / OR 5 / 默认 31），不靠猜。
try:
    tu = post('/sys/login', {'userName': 'u0010', 'password': '123456'})['data']['token']
    r = post('/wf/processInstance/page', {'pageNum': 1, 'pageSize': 5}, tu)
    check('W12 已授默认族端点放行（wf:processInstance:page）', r.get('code') == 0, r)
    # jumpAbleTaskNameList 的码种子里根本不存在，只有 OR 族的 wf:processTask:execute 命中才放行
    r = post('/wf/processTask/jumpAbleTaskNameList', {'taskId': '1'}, tu)
    check('W13 OR 族任一命中即放行（不是 AND）', r.get('code') != 99990406, r)
    tw = post('/sys/login', {'userName': 'wuhao', 'password': '123456'})['data']['token']
    for act, tag in (('stats/overview', 'W14'), ('stats/group', 'W15')):
        r = post('/wf/processInstance/' + act, {}, tw)
        check(tag + ' 零角色账号也拿得到分析页统计（登录即放行）', r.get('code') == 0, r)
    r = post('/wf/processInstance/page', {'pageNum': 1, 'pageSize': 5}, tw)
    # 账号是不是“无该权限码”由 permCode 现读：种子/历史授权可能已经给 wuhao 授过码，
    # 写死“必然被拒”会把数据变化读成产品回归（2026-12-12 实测 wuhao 名下 3 个角色）。
    pc = post('/sys/user/permCode', {}, tw)
    codes = (pc.get('data') or []) if isinstance(pc.get('data'), list) else []
    if 'wf:processInstance:page' in codes:
        print('SKIP W16 wuhao 现读已带 wf:processInstance:page（种子/历史授权），本格不做拒判')
    else:
        check('W16 无该权限码账号调默认族端点仍拒（登录≠万能）',
              r.get('code') == 99990406 and 'wf:processInstance:page' in (r.get('msg') or ''), r)
except Exception as e:  # 种子账号不在了也要报出来，别静默跳过
    check('W12~W16 非超管档可跑', False, e)

# ---- 参与人名字投影（2026-12-12 修的两处 sys 缺陷回归闸）----
# user_by_id 曾走 user_detail_of(u, None)：dept/post 名字全空 ⇒ 实例 ext 的
# u_deptName/u_postName 恒空；根因第二条是 user_table 的 cols 里没有 post_id、
# 行映射又写死 None。判据不写死名字，先让 /sys/user/page 自证这个账号有没有部门/岗位，
# 再看实例 ext 有没有跟上来——换种子库也不会假红。
try:
    # 用 u0010（种子 role「manage」，现读含 wf:processInstance:startAndExecute）做“带部门的普通
    # 账号发起”格：wuhao 在全新种子库零角色、无发起码（老 dev 库漂移出 3 个角色才误绿过，见 W16 注）
    tw2 = post('/sys/login', {'userName': 'u0010', 'password': '123456'})['data']['token']
    page = post('/sys/user/page', {'pageNum': 1, 'pageSize': 5, 'keywords': 'u0010'}, t)
    prow = (((page.get('data') or {}).get('rows') or [{}]) or [{}])[0]
    want_dept = prow.get('deptName') or ''
    want_post = prow.get('postName') or ''
    r = post('/wf/processInstance/startAndExecute', {'processDefineId': define_id}, tw2)
    inst2 = (r.get('data') or {}).get('processInstanceId')
    check('W17 带部门的普通账号发起', r.get('code') == 0 and bool(inst2), r)
    d = post('/wf/processInstance/detail', {'id': inst2}, tw2)
    ext = ((d.get('data') or {}).get('ext') or {})
    check('W18 ext.u_deptName 与用户部门一致（不是空串）',
          bool(want_dept) and ext.get('u_deptName') == want_dept,
          (want_dept, ext.get('u_deptName')))
    if want_post:
        check('W19 ext.u_postName 与用户岗位一致', ext.get('u_postName') == want_post,
              (want_post, ext.get('u_postName')))
except Exception as e:  # 账号不在了也要报出来，别静默跳过
    check('W17~W19 参与人名字投影可跑', False, e)

print('== wf_lifecycle: OK %d FAIL %d' % (ok, bad))
raise SystemExit(0 if bad == 0 else 1)
