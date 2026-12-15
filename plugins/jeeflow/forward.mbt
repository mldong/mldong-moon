// Plugin 实现 —— descriptor 趟一（纯数据）+ initialize 趟二（live 供数 + 引擎装配 + 注册路由）。
// initialize 时序：经 SysQueryApi/DevQueryApi 现查 user/dept/role/post → 组引擎 Ctx（异步 SPI
// 闭包读查询端口）→ Facade::make → 逐条注册 /wf/{action} 路由（handler 捕获各自 action，全转发
// Facade::flow；operator=登录主体 login_id 注入 args）。

///|
fn i64s(v : Int64?) -> String {
  match v {
    Some(n) => n.to_string()
    None => ""
  }
}

///|
fn s_or(v : String?, fallback : String) -> String {
  match v {
    Some(s) => s
    None => fallback
  }
}

///|
/// 引擎墙钟基准（issues/120「宿主必须注入」在 moon 栈的落点）。
/// MoonBit core 无时区出口 ⇒ 引擎默认臂恒 UTC；而委托时间窗、任务到期时刻这些**按墙钟串存库、
/// 按墙钟串比对**的值，是调用方按部署环境墙钟提交/回读的（其余 13 栈 host==容器==库会话钟，天然对齐）。
/// 不注入的后果不是"显示差 8 小时"而是功能失能：now±1h 的窗永不覆盖引擎眼中的 now ⇒
/// 委托代理人并进不去（工作流门禁 L2-17/L2-18/L2-29 三格同时红，10-08 实测）。
/// 基准取「数据所在库的会话墙钟 − UTC」的秒差：库在 +08 的部署里引擎随宿主，库配 UTC 的部署里
/// 引擎仍 UTC——不写死时区，也不需要一键包新增 env（compose 结构不动）。
/// `initialize` 是同步签名（装载器在装载事务里跑它）⇒ 取数落在首条 /wf 请求上，探测一次后缓存。
let clock_probed : Ref[Bool] = Ref(false)

async fn ensure_engine_clock(repo : @jrepo.MysqlRepository) -> Unit {
  if clock_probed.val {
    return ()
  }
  clock_probed.val = true
  let mut offset = 0L
  try {
    let conn = repo.open_raw()
    let rows = @jrepo.q(
      conn,
      "SELECT TIMESTAMPDIFF(SECOND, UTC_TIMESTAMP(), NOW()) AS tz_off",
      [],
    )
    if rows.length() > 0 {
      match rows[0].by_name("tz_off") {
        Some(v) =>
          offset = match v {
            @moondb.Int64(n) => n
            @moondb.Int(n) => n.to_int64()
            @moondb.Double(d) => d.to_int64()
            @moondb.Text(s) => @core.parse_i64_lenient(s).unwrap_or(0L)
            _ => 0L
          }
        None => ()
      }
    }
    @client.MysqlConn::close(conn)
  } catch {
    // 探不到库钟就维持引擎默认（UTC）。静默回落是这台机器上最贵的一种错：
    // 基准错了不报红、只让整条委托链静默失能，所以必须留一行。
    e => println("[jeeflow] 库钟基准探测失败，引擎墙钟回落 UTC: " + e.message())
  }
  let base = offset
  @model.set_clock(Some(fn() { @model.format_unix_utc(@model.epoch_secs() + base) }))
  println("[jeeflow] 引擎墙钟基准＝库会话墙钟（UTC 偏移 \{offset / 3600L}h）")
}

///|
fn wf_handler(
  ctx : @spi.Ctx[@jrepo.MysqlRepository, @jrepo.MysqlRepository],
  repo : @jrepo.MysqlRepository,
  action : String,
) -> @mb.Handler {
  @web.wrap(async fn(request) -> Json raise @core.MldongError {
    // 引擎墙钟基准：首条请求探一次（旁路失能不拦请求，探测失败有留痕行）
    ensure_engine_clock(repo) catch {
      e => println("[jeeflow] 引擎墙钟基准注入异常: \{e}")
    }
    // body 容错：空 body 当空对象（与 jeeflow demo 同口径），坏 JSON 交 wrap 统一转 99990001
    let body = @web.json_body(request) catch { _ => @jf.empty_object() }
    let args : Map[String, Json] = match body {
      Json::Object(m) => m
      _ => raise @core.MldongError::InvalidInput("body 必须是 JSON 对象")
    }
    let principal = @web.ctx_of(request)
    args["operator"] = @jf.string_of(principal.login_id)
    // audit8 R111：一请求一仓储实例＋动作级事务；ext 与主仓共用同一派生实例，事务覆盖两条腿。
    let r = repo.new_request()
    let f = @facade.Facade::make(ctx.for_request(r, r))
    let original : Ref[Json] = Ref(@jf.empty_object())
    let rollback = Ref(false)
    try {
      r.execute_in_tx(async fn(_rr) {
        let out = f.flow(action, args)
        original.val = out
        if @jf.get_i64(out, "code").unwrap_or(0L) != 0L {
          rollback.val = true
          raise @jerr.Business("rollback")
        }
      })
      original.val
    } catch {
      _ =>
        if rollback.val {
          original.val
        } else {
          raise @core.MldongError::Internal("jeeflow flow 事务失败")
        }
    }
  })
}

///|
/// 包内 upcast 消费 Plugin impl（装载器经此取 trait object）
pub fn JeeflowPlugin::as_plugin(self : JeeflowPlugin) -> &@api.Plugin {
  self
}

///|
pub extend JeeflowPlugin with @api.Plugin::{descriptor, on_enable, initialize, on_disable}

///|
pub impl @api.Plugin for JeeflowPlugin with fn descriptor(
  self : JeeflowPlugin,
) -> @api.PluginDescriptor {
  let _ = self
  jeeflow_descriptor()
}

///|
pub impl @api.Plugin for JeeflowPlugin with fn initialize(
  self : JeeflowPlugin,
  ctx : @api.PluginContext,
) -> Unit raise {
  // ① 引擎装配：三个供数 SPI 闭包 = **live 调框架查询端口**（issues/146 引擎轮之后才成立——
  //    供数 SPI 是 async 形状 ⇒ 闭包里可以 await 查库；v1 的启动期全量快照已整段删除，
  //    运行期新增用户/调岗/换领导免重启即被解析，规模上限也随之消亡）。
  let sys = ctx.sys_query
  let repo = @jrepo.MysqlRepository::make(@jrepo.MysqlConfig::{
    host: self.config.host,
    port: self.config.port,
    user: self.config.user,
    password: self.config.password,
    database: self.config.database,
  })
  // ext 仓储 = 同一 MysqlRepository（wf_process_design 等外置表；boot4 JdbcProcessExtRepository 同位）
  let ectx = @spi.Ctx::new(repo, repo)
  let gen = @id_gen.DefaultIdGenerator::new(2L)
  let ectx2 = ectx.with_id_generator(fn() { gen.next_id() })
  // IUserProvider：引擎给的 uid 就是 sys_user.id 的字符串形态（v1 快照的键同一口径）
  let live_user : (async (String) -> @model.UserInfo? raise @jerr.JeeflowError) = async fn(
    uid : String
  ) raise @jerr.JeeflowError {
    match @core.parse_i64_lenient(uid) {
      None => None
      Some(id) =>
        try {
          match sys.user_by_id(id) {
            Some(r) =>
              Some(
                @model.UserInfo::make(
                  user_id=uid,
                  real_name=r.real_name,
                  dept_id=i64s(r.dept_id),
                  dept_name=s_or(r.dept_name, ""),
                  post_id=i64s(r.post_id),
                  post_name=s_or(r.post_name, ""),
                ),
              )
            None => None
          }
        } catch {
          // 框架查询端口报错不外泄成"发起炸掉"，也不静默当"没这个人"——
          // 引擎侧 add_user_info/dept_id_of 各自吞异常成空值，这里保留一次显式失败点
          _ => raise @jerr.Internal("sys_query.user_by_id 供数失败")
        }
    }
  }
  let ectx3 = ectx2.with_user_provider(live_user)
  // IOrgUserProvider：部门领导 / 主职领导 / 角色找人，逐次现查（dept_list 是小表，
  // 角色面 role_user_pairs 全量在册对——两者都按调用点过滤，不再常驻内存）
  let org_fns : @spi.OrgUserProviderFns = {
    find_dept_leaders: async fn(dept_id : String) raise @jerr.JeeflowError {
      match @core.parse_i64_lenient(dept_id) {
        None => []
        Some(id) =>
          try {
            match sys.dept_by_id(id) {
              Some(d) => d.leader_ids
              None => []
            }
          } catch {
            _ => raise @jerr.Internal("sys_query.dept_by_id 供数失败")
          }
      }
    },
    find_dept_main_leaders: async fn(dept_id : String) raise @jerr.JeeflowError {
      match @core.parse_i64_lenient(dept_id) {
        None => []
        Some(id) =>
          try {
            match sys.dept_by_id(id) {
              Some(d) =>
                match d.main_leader_id {
                  Some(ml) => [ml.to_string()]
                  None => []
                }
              None => []
            }
          } catch {
            _ => raise @jerr.Internal("sys_query.dept_by_id 供数失败")
          }
      }
    },
    find_by_role: async fn(role_code : String) raise @jerr.JeeflowError {
      try {
        let out : Array[String] = []
        for p in sys.role_user_pairs() {
          if p.role_code == role_code {
            out.push(p.user_id)
          }
        }
        out
      } catch {
        _ => raise @jerr.Internal("sys_query.role_user_pairs 供数失败")
      }
    },
  }
  // IPostUserProvider（issues/259）：岗位编码只认 sys_post.code，成员按 sys_user.post_id 现查。
  // post_by_code 走精确唯一编码查询，不受 post_list 的 500 条分页上限影响；BaseDao 自动带
  // is_deleted=0。user_list 当前轻量投影不带 post_id，因此成员仍走只读 DevQueryApi.rows_by_column：
  // 列名过 information_schema 真列白名单、值参数化，且与 role_user_pairs 一样只过滤逻辑删除。
  let post_fns : @spi.PostUserProviderFns = {
    find_by_post: async fn(post_code : String) raise @jerr.JeeflowError {
      if post_code.is_empty() {
        return []
      }
      try {
        match sys.post_by_code(post_code) {
          None => []
          Some(post) =>
            post_member_ids(
              post_code,
              [post],
              ctx.dev_query.rows_by_column("sys_user", "post_id", post.id),
            )
        }
      } catch {
        _ => raise @jerr.Internal("sys_query.post_by_code/dev_query.rows_by_column 岗位供数失败")
      }
    },
  }
  let ectx4 = ectx3.with_org_user_provider(org_fns).with_post_user_provider(post_fns)
  // IUserSearchProvider：候选人搜索走 user_page 真分页（关键字模糊 + 服务端分页），
  // 不再是内存全表过滤
  let ectx5 = ectx4.with_user_search_provider({
    page: async fn(query : @model.PageQuery) raise @jerr.JeeflowError {
      let kw = s_or(query.keywords(), "")
      try {
        let p = sys.user_page({
          page: query.page_num().to_int(),
          size: query.page_size().to_int(),
          keywords: kw,
        })
        let rows : Array[Map[String, Json]] = []
        for u in p.rows {
          rows.push(user_row(u))
        }
        @model.PageResult::new(
          query.page_num(),
          query.page_size(),
          p.record_count.to_int64(),
          rows,
        )
      } catch {
        _ => raise @jerr.Internal("sys_query.user_page 供数失败")
      }
    },
    find_by_id: async fn(uid : String) raise @jerr.JeeflowError {
      match @core.parse_i64_lenient(uid) {
        None => None
        Some(id) =>
          try {
            match sys.user_by_id(id) {
              Some(u) => Some(user_row(u))
              None => None
            }
          } catch {
            _ => raise @jerr.Internal("sys_query.user_by_id 供数失败")
          }
      }
    },
  })
  println("[jeeflow] 供数＝live 调框架查询端口（v1 启动期快照已删，运行期数据变更免重启生效）")
  // ④ 内置取人 handler 注册（boot4 WfHandlerRegistryConfig 同位；键＝spec/07 的 FQCN 原样串）
  //    没有这一步，流程 JSON 里的 "assignmentHandler" 在 moon 上无人解析（引擎按"未注册⇒记日志
  //    并照常落历史行续流"处理，静默不炸但零参与者）。注册后部门领导/分管/角色三族都经 org 闭包，
  //    而 org 闭包是 live 的 ⇒ 运行期改部门领导、改角色成员，下一张单即时生效（免重启）。
  let base : @itl.OrgAssignBase = { user: Some(live_user), org: Some(org_fns) }
  ectx5.register_assignment_handler(
    "com.mldong.jeeflow.interceptor.impl.OperatorAssignmentHandler",
    @itl.operator_assignment_handler(),
  )
  ectx5.register_assignment_handler(
    "com.mldong.jeeflow.interceptor.impl.OrgUserAssignmentHandlers$ApplicantDeptLeaderAssignmentHandler",
    @itl.applicant_dept_leader_handler(base, main=false),
  )
  ectx5.register_assignment_handler(
    "com.mldong.jeeflow.interceptor.impl.OrgUserAssignmentHandlers$ApplicantDeptMainLeaderAssignmentHandler",
    @itl.applicant_dept_leader_handler(base, main=true),
  )
  ectx5.register_assignment_handler(
    "com.mldong.jeeflow.interceptor.impl.OrgUserAssignmentHandlers$DeptLeaderAssignmentHandler",
    @itl.dept_leader_handler(base, main=false),
  )
  ectx5.register_assignment_handler(
    "com.mldong.jeeflow.interceptor.impl.OrgUserAssignmentHandlers$DeptMainLeaderAssignmentHandler",
    @itl.dept_leader_handler(base, main=true),
  )
  ectx5.register_assignment_handler(
    "com.mldong.jeeflow.interceptor.impl.FormFieldAssigneeHandler",
    @itl.form_field_assignee_handler(),
  )
  ectx5.register_assignment_handler(
    "com.mldong.jeeflow.interceptor.impl.OrgUserAssignmentHandlers$TaskRoleAssigneeHandler",
    @itl.task_role_assignee_handler(Some(org_fns)),
  )
  // issues/254：表单指定用户（HR 代员工提交／代理申请）取**该员工**部门的经理／分管领导。
  // 注册名＝引擎侧同一枚顶级类 FQCN（不带 $），八语言契约 §3.2 四档并集＋§3.4 失败即空不抛。
  ectx5.register_assignment_handler(
    "com.mldong.jeeflow.interceptor.impl.FormUserDeptLeaderAssignmentHandler",
    @itl.form_user_dept_leader_handler(base, main=false),
  )
  ectx5.register_assignment_handler(
    "com.mldong.jeeflow.interceptor.impl.FormUserDeptMainLeaderAssignmentHandler",
    @itl.form_user_dept_leader_handler(base, main=true),
  )
  // issues/258：表单直接给 1–N 个部门 id，分别取这些部门的负责人／分管领导。
  ectx5.register_assignment_handler(
    "com.mldong.jeeflow.interceptor.impl.FormDeptLeaderAssignmentHandler",
    @itl.form_dept_leader_handler(base, main=false),
  )
  ectx5.register_assignment_handler(
    "com.mldong.jeeflow.interceptor.impl.FormDeptMainLeaderAssignmentHandler",
    @itl.form_dept_leader_handler(base, main=true),
  )
  install_post_assignment_handlers(ectx5, Some(post_fns))
  println("[jeeflow] 内置取人 handler 注册完成（含任务节点岗位与表单岗位）")
  // ⑦ 站内信监听器（boot4 WfMessageProcessEventListener 那 383 行的 moon 同位；issues/146 缺口三）
  //    订阅引擎已发的三支：任务开始→提醒每位参与者、实例结束→提醒发起人、抄送创建→提醒抄送对象。
  //    这件事在 0.1.28 之前做不了：监听器是同步闭包，闭包里 await 不了写库。
  let notifier : (async (@event.ProcessEvent) -> Unit raise @jerr.JeeflowError) = async fn(
    ev : @event.ProcessEvent
  ) raise @jerr.JeeflowError {
    match ev.event_type() {
      @event.ProcessTaskStart => {
        // biz_id 记**实例 id** 不记 taskId（码 3 载荷带 instanceId 是 §11.3 的硬要求）：
        // 消费面（消息分页按实例归堆、移动端角标、门禁 L2-11）一律按实例查，记 taskId 查不到
        let inst_id = ev.data.get_i64_or("instanceId", 0L)
        for actor in ev.data.get_string_array("actors") {
          notify_wf(ctx, msg_todo, "您有新的待办事项", actor, inst_id, "/wf/task")
        }
      }
      @event.ProcessInstanceEnd => {
        // 码 2 的载荷只有 instanceId+state ⇒ 发起人从实例行现读（同一份引擎仓储）
        match @spi.ProcessRepository::find_instance_by_id(repo, ev.source_id()) {
          Some(inst) => notify_wf(
            ctx, msg_notice, "您的流程已办结", inst.operator, inst.instance_id, "/wf/instance"
          )
          None => ()
        }
      }
      @event.CcCreate => match ev.cc_actor_id() {
        Some(actor) => notify_wf(
          ctx, msg_notice, "流程抄送给您", actor, ev.source_id(), "/wf/instance"
        )
        None => ()
      }
      _ => ()
    }
  }
  let _ = ectx5.register_event_listener(notifier)
  // ⑥ wf 字典供数（boot4 WfProcessDictService / CustomDictService 的 moon 同位；契约＝UC-0432）
  //    条目逐字取自引擎注册表（零硬码）。两档分家：
  //      expose → 引擎 7 支枚举字典：进 customDictList（声明即曝光）且 getByDictType 应答；
  //      answer → 4 类运行时调度键（value=类全名）：只应答不曝光（owner 2026-09-26 拍板，断言③）。
  let jenums = @jmeta.EnumDictRegistry::new()
  let exposed = jenums.list_dict_keys()
  for key in exposed {
    let items = match jenums.get_dict(key) {
      Some(v) => v
      None => []
    }
    let pairs : Array[(String, String)] = []
    for it in items {
      pairs.push((it.value(), it.label()))
    }
    ctx.dicts.expose(wf_build_dict(wf_dict_label(key), key, pairs))
  }
  let jhandlers = @jmeta.HandlerRegistry::new()
  let spec : Array[(String, String, String)] = [
    ("wf_assignment_handler", "AssignmentHandler", "流程办理人处理器"),
    ("wf_candidate_handler", "CandidateHandler", "候选人处理器"),
    ("wf_flow_interceptor_pre_process", "FlowInterceptorPreProcess", "流程前置拦截器"),
    ("wf_flow_interceptor_post_process", "FlowInterceptorPostProcess", "流程后置拦截器"),
  ]
  for s in spec {
    let ms = jhandlers.list_handlers(s.1)
    let pairs : Array[(String, String)] = []
    for m in ms {
      pairs.push((m.class_name(), m.display_name()))
    }
    ctx.dicts.answer(wf_str_dict(s.2, s.0, pairs))
  }
  println("[jeeflow] wf 字典供数：引擎枚举 \{exposed.length()} 支曝光 + 4 类调度键只应答")
  // ⑦ persist 装配（issues/151 X10 收口）：元数据＝information_schema 真列 ∪ dev 台账字段语义，
  //   写侧＝引擎 MetaTableWriter 包住 MysqlTableWriter（storageType 五档），读侧＝MetaTableReader
  //   接框架 dev_query（JSON 回解／EXPAND 还原／子表组装）。台账没这张表 ⇒ 只剩真列一档，
  //   形状与 0.1.31/0.1.32 逐字相同（全 NORMAL、字段名＝列名）⇒ 对既有流程零行为增量。
  //   表侧权限一律"可编辑"——字段权限落在**节点** properties.field 的 PERMISSION_* 上，
  //   引擎 intercept_sync 已按节点过滤。
  //   写侧握**同一个 repo 实例** ⇒ 与 wf_* 共用事务槽（issues/149 的能力面）。
  //   未配置 persistMode 的定义在 intercept 首行就 return ⇒ 这一步对既有流程零行为增量。
  let dev = ctx.dev_query
  let meta_provider : @persist.DynamicMetaProviderFns = {
    load_table_meta: async fn(table : String) raise @jerr.JeeflowError {
      let cols = try {
        dev.table_columns(table)
      } catch {
        _ => raise @jerr.Internal("dev_query.table_columns 取元数据失败: \{table}")
      }
      if cols.is_empty() {
        // 表不存在 ⇒ None（引擎按"表元数据不存在"报错），与 java provider 返回 null 同语义
        None
      } else {
        // 台账只是语义的**加料**，不是读写的前提：取不到就退回真列档（＝0.1.32 的形状），
        // 业务数据的读写不因一次台账查询失败而中断
        let sems = try {
          dev.field_semantics(table)
        } catch {
          _ => []
        }
        Some(meta_from_ledger(table, cols, sems))
      }
    },
  }
  // 元数据驱动写侧包住基础 writer（spec/10 §4「演进而非推翻」）：`load_table_meta` 给 None
  //（表不存在）之外的情况一律按元数据 storageType 组装；台账全 NORMAL 时逐字等价于基础档
  let table_writer = @persist.MetaTableWriter::make(
    @jrepo.MysqlTableWriter::from_repo(repo),
    meta_provider,
  )
  let persist_itc = @persist.PersistPostInterceptor::make_from_provider(meta_provider, table_writer)
  let _ = ectx5.register_interceptor(persist_itc.as_interceptor())
  // audit8 R91 以及连门禁问题：流程 JSON 的 postInterceptors 声明用 java 类全名，
  // 须按名注册；只挂恒挂数组时节点级声明会报「拦截器未注册」。
  ectx5.register_named_interceptor(
    "com.mldong.jeeflow.persist.interceptor.PersistPostInterceptor",
    persist_itc.as_interceptor(),
  )
  println("[jeeflow] persist 装配：后置拦截器 1 支（元数据＝dev_query 内省）+ bizData 读侧已注册")
  // bizData 回显交给引擎 MetaTableReader（java `readByProcessInstance` 同形）：先按
  // process_instance_id 取主表单行，再按元数据反序列化——JSON 档回解、EXPAND 还原成对象且
  // 展开列不重复平铺、ONE2ONE 组装对象、ONE2MANY 按外键取多行组装数组（spec/10 §6）。
  // 无台账 ⇒ 元数据＝真列一档 ⇒ 出口形状＝原样行（字段名＝列名），与 0.1.32 同形。
  // 动态读面返回的行键是 camelCase，而引擎 MetaTableReader 的 strict 匹配按列名（snake_case）取数；
  // 不回转会把每一列都当“元数据外列”再小写平铺一次（bizData 出口键变 companyname）。
  let snake_keys = fn(m : Map[String, Json]) -> Map[String, Json] {
    let out : Map[String, Json] = Map([])
    for k, v in m {
      let _ = out.set(@core.to_underscore(k), v)
    }
    out
  }
  let biz_fns : @persist.DynamicTableReaderFns = {
    row_by_key: async fn(k) raise @jerr.JeeflowError {
      try {
        match dev.row_by_column(k.table, k.column, k.value) {
          Some(m) => Some(snake_keys(m))
          None => None
        }
      } catch {
        // 不外泄框架原文（引擎侧统一收口成「业务数据读取失败」+ 日志），这里只留一次显式失败点
        _ => raise @jerr.Internal("dev_query.row_by_column 业务数据读取失败")
      }
    },
    rows_by_key: async fn(k) raise @jerr.JeeflowError {
      try {
        let rows = dev.rows_by_column(k.table, k.column, k.value)
        let out : Array[Map[String, Json]] = []
        for r in rows { out.push(snake_keys(r)) }
        out
      } catch {
        _ => raise @jerr.Internal("dev_query.rows_by_column 子表数据读取失败")
      }
    },
  }
  let biz_reader = @persist.MetaTableReader::make(meta_provider, biz_fns)
  // 引擎传进来的 tableName 请求参数不参与选路，表名取自流程定义 relTableName（签名与
  // Ctx.biz_data_reader 逐字相同 ⇒ facade 的 bizData 出口与 issues/137 泄漏纪律都不动）
  let ectx6 = ectx5.with_biz_data_reader(biz_reader.as_biz_data_reader())
  // ⑤ 注册 /wf/{action} 路由（guard 链鉴权，权限码已在 policy 片段合入）
  for a in jeeflow_actions {
    ctx.routes.route("POST", "/wf/\{a}", wf_handler(ectx6, repo, a))
  }
  // 未知 action 兜底位：必须排在全部 action 静态位**之后**注册（moonback Trie 先静态前缀后通配，
  // 顺序反了通配位会抢走真实 action 的命中）
  ctx.routes.route("POST", "/wf/*rest", wf_unknown_handler())
  // ⑧ 定时作业：wf.timeout 到期提醒（E14）—— 表属引擎（wf_*），调度归 sys，
  //    本插件只供作业体；默认启用（每分钟扫一轮），自动同意由 env 开关控制（默认关）。
  ctx.timers.register_job(
    WF_TIMEOUT_ACTION,
    WfTimeoutJob::{
      repo,
      ctx: ectx6,
      messages: ctx.messages,
      auto_approve: wf_timeout_auto_approve(),
      notified: Map([]),
    },
    WF_TIMEOUT_CRON,
    true,
  )
  println(
    "[jeeflow] 路由注册完成：\{jeeflow_actions.length()} 条 POST /wf/{action} + 1 条未知 action 兜底",
  )
}

///|
pub impl @api.Plugin for JeeflowPlugin with fn on_enable(
  self : JeeflowPlugin,
  ctx : @api.PluginContext,
) -> Unit {
  let _ = self
  let _ = ctx
}

///|
pub impl @api.Plugin for JeeflowPlugin with fn on_disable(
  self : JeeflowPlugin,
  ctx : @api.PluginContext,
) -> Unit raise {
  let _ = self
  let _ = ctx
}

///|
/// 引擎枚举字典的中文名（只影响 customDictList 的 name 列；key 与条目一律取自引擎注册表）
fn wf_dict_label(key : String) -> String {
  match key {
    "wf_process_define_state" => "流程定义状态"
    "wf_process_instance_state" => "流程实例状态"
    "wf_process_submit_type" => "流程提交类型"
    "wf_process_task_state" => "流程任务状态"
    "wf_process_task_type" => "流程任务类型"
    "wf_process_task_perform_type" => "流程任务办理类型"
    "wf_countersign_type" => "会签类型"
    _ => key
  }
}

///|
/// 引擎字典 → 框架 DictModel：码值全为整数就按数值码（data_type=2，boot2 int_dict 同位），
/// 否则退回字符串码档（data_type=1）。判定用现读的码表本身，不额外维护枚举清单。
fn wf_build_dict(name : String, key : String, pairs : Array[(String, String)]) -> @core.DictModel {
  let vals : Array[@core.IntVal] = []
  let mut numeric = pairs.length() > 0
  for kv in pairs {
    match @core.parse_i64_lenient(kv.0) {
      Some(n) => vals.push({ code: n.to_int(), label: kv.1 })
      None => numeric = false
    }
  }
  if numeric {
    @core.int_dict(name, key, vals)
  } else {
    wf_str_dict(name, key, pairs)
  }
}

///|
/// 字符串码档：dict_item_value 出字符串（UC-0426/框架 ext 同语义，None 不出键）
fn wf_str_dict(name : String, key : String, pairs : Array[(String, String)]) -> @core.DictModel {
  let items : Array[@core.DictItemModel] = []
  for kv in pairs {
    let it : @core.DictItemModel = {
      name: kv.1,
      dict_item_value: @jf.string_of(kv.0),
      dict_item_key: kv.0,
      ext: None,
    }
    items.push(it)
  }
  let m : @core.DictModel = { name, dict_key: key, data_type: Some(1), items }
  m
}

///|
/// sys_message.msg_type 两档（框架枚举 sys_message_msg_type：10＝待办消息 / 20＝通知消息；
/// 插件不依赖 moon-sys，码值在此对齐并注明出处——1＝系统通知那一档不承载 wf 流程消息）
let msg_todo : Int = 10
let msg_notice : Int = 20

///|
/// sys_message.biz_type 的**子分类段**，跨栈一律 "WORKFLOW"（Java 基座落 {appCode}_WORKFLOW、
/// goframe/salvo 落裸 WORKFLOW；moon 的投递面按 ctx.app_code 自动补前缀 ⇒ 这里只交子分类，
/// 消费侧 listByType/未读计数与门禁 L2-11 都只比子分类）
let wf_biz_type : String = "WORKFLOW"

///|
/// 未注册 action 的统一信封兜底（gate L1-05，以及 L2-13 的 `processDefine/save|update` 两腿）。
/// 其余 13 栈由控制器动态转发、引擎 dispatch 答「未知」；moon 是显式位面，未声明即无此能力，
/// 所以兜底位**不进引擎**——否则等于给清单外的 action 开一条"仅登录"的可达面。
/// 文案取引擎 `UnknownAction` 原话（`未知 action: X`，码 ERR_BUSINESS=99999999），跨栈信封同形。
fn wf_unknown_handler() -> @mb.Handler {
  @web.wrap(fn(request) -> Json {
    let action = match request.params.get("rest") {
      Some(v) => v.to_owned()
      None => ""
    }
    @core.fail(99999999, @jerr.UnknownAction(action).message())
  })
}

///|
fn json_i64(v : Json) -> Int64? {
  match v {
    Json::String(s) => @core.parse_i64_lenient(s)
    Json::Number(_, ..) => @jf.as_i64(v)
    _ => None
  }
}

///|
pub fn post_id_by_code(posts : Array[@api.SysPostDetail], post_code : String) -> Int64? {
  for p in posts {
    if p.code == post_code {
      return Some(p.id)
    }
  }
  None
}

///|
fn row_user_id(row : Map[String, Json]) -> String? {
  match row.get("id") {
    Some(Json::String(s)) => {
      let id = s.trim(chars=" \t\r\n").to_owned()
      if id.is_empty() { None } else { Some(id) }
    }
    Some(Json::Number(n, ..)) => Some(n.to_string())
    _ => None
  }
}

///|
/// 数字 ID 按数值排在前，非数字 ID 按字符串字典序排在后；同值保持原顺序。
fn compare_user_ids(a : String, b : String) -> Int {
  match (@core.parse_i64_lenient(a), @core.parse_i64_lenient(b)) {
    (Some(x), Some(y)) => x.compare(y)
    (Some(_), None) => -1
    (None, Some(_)) => 1
    (None, None) => @model.cmp_str(a, b)
  }
}

///|
/// 稳定插入排序：避免 wasm core sort 对 String::compare 的已知异常，同时保留同值输入顺序。
fn sort_user_ids(ids : Array[String]) -> Unit {
  for i in 1..<ids.length() {
    let key = ids[i]
    let mut j = i - 1
    while j >= 0 && compare_user_ids(ids[j], key) > 0 {
      ids[j + 1] = ids[j]
      j = j - 1
    }
    ids[j + 1] = key
  }
}

///|
/// 岗位成员纯函数：先按 post.code 精确取岗位 id，再筛 row.postId，最后稳定排序 userId。
/// rows 来自 DevQueryApi.rows_by_column，删除用户已由该查询端口过滤；这里仍复核 postId，
/// 防止调用方误把别的岗位行交进来。公开仅为插件黑盒测试，不构成新的宿主能力。
pub fn post_member_ids(
  post_code : String,
  posts : Array[@api.SysPostDetail],
  rows : Array[Map[String, Json]],
) -> Array[String] {
  if post_code.is_empty() {
    return []
  }
  let post_id = match post_id_by_code(posts, post_code) {
    Some(id) => id
    None => return []
  }
  let out : Array[String] = []
  for row in rows {
    match row.get("postId") {
      Some(v) =>
        if json_i64(v) == Some(post_id) {
          match row_user_id(row) {
            Some(uid) => out.push(uid)
            None => ()
          }
        }
      None => ()
    }
  }
  sort_user_ids(out)
  out
}

///|
/// 插件自己的运行时注册入口：initialize 必须调它，测试才能钉住两枚 FQCN 真已落注册表。
pub fn[R, E] install_post_assignment_handlers(
  ctx : @spi.Ctx[R, E],
  post : @spi.PostUserProviderFns?,
) -> Unit {
  @itl.register_post_assignment_handlers(ctx, post)
}

///|
/// 候选人行投影（IUserSearchProvider 的两个方法共用；键名＝前端候选人表口径）
fn user_row(u : @api.SysUserDetail) -> Map[String, Json] {
  let row : Map[String, Json] = Map([])
  row["id"] = @jf.string_of(u.id.to_string())
  row["userId"] = @jf.string_of(u.user_name)
  row["realName"] = @jf.string_of(u.real_name)
  row["deptName"] = @jf.string_of(s_or(u.dept_name, ""))
  row
}

///|
/// 发一条 wf 站内信（接收人是字符串 id：非数字直接跳过——流程参与者可以是 applicant/角色码等占位）
async fn notify_wf(
  ctx : @api.PluginContext,
  msg_type : Int,
  title : String,
  receiver : String,
  biz_id : Int64,
  url : String,
) -> Unit raise @jerr.JeeflowError {
  let uid_opt = @core.parse_i64_lenient(receiver)
  match uid_opt {
    None => ()
    Some(uid) =>
      try {
        ctx.messages.send({
          title,
          content: None,
          msg_type,
          biz_type: wf_biz_type,
          biz_id: Some(biz_id),
          receiver_user_id: uid,
          url: Some(url),
        })
      } catch {
        // 站内信是通知旁路：失败不外抛成流程错误（引擎侧逐监听器兜底已隔离）。
        // ⚠ 兜底会把这里的 raise 咽掉，所以先 println 留痕——否则"没发消息"查不到原因。
        e => {
          println("[jeeflow] 站内信投递失败 msg_type=\{msg_type} 收件人=\{receiver} 原因=\{@core.MldongError::message(e)}")
          raise @jerr.Internal("站内信投递失败")
        }
      }
  }
}

///|
/// 台账 `ext` 取字符串键；缺键／非字符串 ⇒ 空串（`targetTable`/`foreignKey` 缺省即空，
/// 引擎按"外键回落主表主键"处理）
fn ledger_str(ext : Map[String, Json], key : String) -> String {
  match ext.get(key) {
    Some(Json::String(s)) => s
    _ => ""
  }
}

///|
/// `expandFields` 两种形状都收：spec/10 §2.1 是 `{子字段: 列名}` 对象，而 boot2
/// `LowCodeServiceUtil:797` 读的是**字符串数组**（数组档列名＝子字段名，驼峰↔下划线由引擎 X3
/// 那把尺子在实际读写时归一）。只认对象会把 boot2 形状的台账整批判成"没展开"。
fn ledger_expand_fields(ext : Map[String, Json]) -> Map[String, String] {
  let out : Map[String, String] = Map([])
  match ext.get("expandFields") {
    Some(Json::Object(obj)) =>
      for sub_name, col in obj {
        match col {
          Json::String(c) => { let _ = out.set(sub_name, c) }
          _ => ()
        }
      }
    Some(Json::Array(items)) =>
      for it in items {
        match it {
          Json::String(sub_name) => { let _ = out.set(sub_name, sub_name) }
          _ => ()
        }
      }
    _ => ()
  }
  out
}

///|
/// 真列清单里找与 `want` 归一相等的**库中真列名**（引擎 X3 那把尺子，issues/151）；没有 ⇒ None
fn real_column(cols : Array[@api.DevColumnMeta], want : String) -> String? {
  for c in cols {
    if @persist.column_names_equal(c.name, want) {
      return Some(c.name)
    }
  }
  None
}

///|
/// 真列的库内类型（台账只给字段名，列类型仍以 information_schema 为准）；无 ⇒ 空串
fn column_data_type(cols : Array[@api.DevColumnMeta], name : String) -> String {
  for c in cols {
    if c.name == name {
      return c.data_type
    }
  }
  ""
}

///|
/// 「information_schema 真列 ∪ dev 台账语义」→ 引擎 `TableMeta`（spec/10 §2.1 的元数据形状）。
/// 台账命中真列的把语义挂到那一列上（**绝不凭空加列**——写侧只认库里真列）；EXPAND 的展开列
/// 从平铺档里摘掉（读侧不再重复带出）；不占主表单列的字段（EXPAND 本体／ONE2ONE／ONE2MANY，
/// 以及台账写了但库里没有的列）作为独立字段追加。
/// 主键固定 `id`：本栈业务表主键形状已定（BIGINT `id`＋雪花，issues/151 X9 的处置），
/// 台账的 `is_primary` 不参与选路。
/// 纯函数：台账原文已由调用点取好并交下来（`sems` 空 ⇒ 只剩真列一档）。
fn meta_from_ledger(
  table : String,
  cols : Array[@api.DevColumnMeta],
  sems : Array[@api.DevFieldSemantic]
) -> @persist.TableMeta {
  let meta = @persist.TableMeta::make(table, table)
  let enriched : Map[String, @persist.FieldMeta] = Map([])   // 命中的真列 → 带语义字段
  let expanded : Map[String, Bool] = Map([])                 // 被 EXPAND 消费掉的展开列
  let extras : Array[@persist.FieldMeta] = []                // 不占主表单列的字段
  for s in sems {
    let ext : Map[String, Json] =
      match @core.ext_json_opt(Some(s.variable)) {
        Some(Json::Object(obj)) => obj
        _ => Map([])
      }
    // 缺 storageType 键 ⇒ Normal（`Json::Null` 是只读类型，本栈不能拿来构造，故不塞哨兵值）
    let st = match ext.get("storageType") {
      Some(v) => @persist.storage_type_of(v)
      None => @persist.Normal
    }
    let exp = ledger_expand_fields(ext)
    let want = match ledger_str(ext, "columnName") {
      "" => s.field_name
      c => c
    }
    let real = match real_column(cols, want) {
      Some(c) => c
      // 库里没这列：原样带上，引擎写侧的列过滤会丢掉它（不凭空造列，也不炸整条链）
      None => want
    }
    for _, col in exp {
      match real_column(cols, col) {
        Some(c) => { let _ = expanded.set(c, true) }
        None => ()
      }
    }
    let fm = @persist.FieldMeta::make(
      real,
      column_data_type(cols, real),
      s.field_name,
      name=s.field_name,
      storage_type=st,
      expand_fields=exp,
      target_table=ledger_str(ext, "targetTable"),
      foreign_key=ledger_str(ext, "foreignKey"),
    )
    // ⚠ boot2 的 `targetTable`/`foreignKey` 存的是**被关联 schema 的 id** 并二次 getSchema 解析
    //（`LowCodeServiceUtil:818-830`）；本处按 spec/10 §2.1 直接取**表名/列名**，数字形式不解析——
    // 台账今天没有 4/5 档真数据，等有真实配置形态时再定，不在这里猜一套第二语义。
    // 不占主表单列的三类（EXPAND 本体／两张子表档）＋ 台账写了但库里没这列的 ⇒ 追加字段
    let no_main_col = real_column(cols, real) is None
    let standalone = st == @persist.Expand || st == @persist.One2One || st == @persist.One2Many || no_main_col
    if standalone {
      extras.push(fm)
    } else {
      let _ = enriched.set(real, fm)
    }
  }
  for c in cols {
    if expanded.get(c.name) is None {
      let fm = match enriched.get(c.name) {
        Some(f) => f
        // 没台账 ⇒ 字段名取**框架口径的驼峰**（`@core.to_camel_case`），不是列名原样：
        // spec/10 §6 的读侧出口是「表单字段名 → 值」，而本栈业务表的列名是下划线、
        // 表单字段名是驼峰（`generic_row_to_json` 的 UC-0318/0319 出口同理，13 栈的
        // bizData 也一律驼峰）。这里若直接拿列名当字段名，`MetaTableReader` 组装出的
        // bizData 键就会从驼峰翻成下划线 ⇒ 前端审批页取不到值（装配实测照出来的分叉）。
        // 写侧不受影响：引擎 X3 那把尺子对 name/column_name 都按归一后比较。
        None => @persist.FieldMeta::make(c.name, c.data_type, c.name, name=@core.to_camel_case(c.name))
      }
      meta.add_field(fm)
    }
  }
  for f in extras {
    meta.add_field(f)
  }
  // 出口键形统一：台账/真列两档都落驼驼峰出口；
  // 旧台账字段名若是全小写（如 companyname），按真列名归一次驼峰。
  for f in meta.fields {
    if f.name.to_lower() == f.name {
      let camel = @core.to_camel_case(f.column_name)
      if camel != f.column_name {
        f.name = camel
      }
    }
  }
  meta
}
