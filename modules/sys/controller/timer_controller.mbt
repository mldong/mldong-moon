// timer 定时任务面 —— boot2 TimerController 同位。
//
// 2026-12-12 起**真执行**：cron 解析/下一时刻在 moon-hutool/cron，触发面在 moon-hutool/sched
//（`timer_runtime.mbt`），本文只做端点 ↔ 表操作的翻译。
// 管理语义按 UC-0511~0514（docs/contract-tests/base/05-消息短信定时任务.md）：
//   · 对外标识 id 唯一（内置任务 id = actionClass），未知任务六入口一律 99999999；
//   · update/reset 不改启停状态；reset 只按显式 ids，空清单明确失败；
//   · 准备（解析/校验/找任务）全在写入之前，非法 cron 不得先停后报错；
//   · executeImmediate 同步等任务体执行边界，真失败不返回成功。
// 仍保留的边界：表在进程内存（重启按装配期注册的作业重建；自定义条目重启即失）；
// 多实例不选主，详见 timer_runtime.mbt 文件头。

///|
priv struct TimerItem {
  id : String
  timer_name : String
  action_class : String
  cron : String
  mut redis_cron : String
  mut state : Int
  mut remark : String
}

///|
let timer_store : Map[String, TimerItem] = Map([], capacity=0)

///|
/// 装配期种一条内置任务（与 boot2 的 runner bean 同位）：id 就是 actionClass——
/// 对外标识单一（UC-0511 条款 1 不得要各入口分别用 Bean 名/类简单名）。
/// state：1 启用（装配期进调度表）/ 2 停用（等管理面 start）。
fn timer_seed_builtin(id : String, cron : String, state : Int) -> Unit {
  if timer_store.get(id) is Some(_) {
    return
  }
  timer_store.set(
    id,
    TimerItem::{
      id,
      timer_name: id,
      action_class: id,
      cron,
      redis_cron: cron,
      state,
      remark: id,
    },
  )
}

///|
/// 插件作业注册（装载器 `PluginTimerApi` 的实现端）：注册作业体 + 种管理面条目，
/// `enabled=true` 时装配期直接进调度表（对位 boot「默认启用的 runner bean 启动即跑」）。
/// 供数单点：插件只管「作业叫什么、默认 cron 是什么」，表操作仍然只在本包。
pub fn register_plugin_timer_job(
  action_class : String,
  task : &@sched.Task,
  default_cron : String,
  enabled : Bool,
) -> Unit {
  register_timer_job(action_class, task)
  timer_seed_builtin(action_class, default_cron, if enabled { 1 } else { 2 })
  if enabled {
    timer_enable(action_class, action_class, default_cron) catch {
      e =>
        println(
          "[timer] 插件作业 \{action_class} 默认启用失败: \{@core.MldongError::message(e)}",
        )
    }
  }
}

///|
/// 未知任务：六入口同一个错误档（99999999）且 msg 可定位到具体 id。
fn timer_not_found(id : String) -> @core.MldongError {
  @core.MldongError::InvalidParam("任务不存在：" + id)
}

///|
/// 请求里的对外标识（id 优先，其次 name）——错误消息用
fn timer_key_of(body : Json) -> String {
  let id = @core.text_or(body, "id", "")
  if !id.is_empty() {
    return id
  }
  @core.text_or(body, "name", "")
}

///|
/// TimerModel JSON（boot2 TimerModel 同字段；id 字符串）
fn timer_json(t : TimerItem) -> Json {
  {
    "id": Json::string(t.id),
    "timerName": Json::string(t.timer_name),
    "actionClass": Json::string(t.action_class),
    "cron": Json::string(t.cron),
    "redisCron": Json::string(t.redis_cron),
    "state": Json::number(t.state.to_double()),
    "remark": Json::string(t.remark),
  }
}

///|
/// id|name 双键取（boot2 param.get("id",param.getStr("name")) 同语义）
fn timer_find(body : Json) -> TimerItem? {
  let id = @core.text_or(body, "id", "")
  let name = if id.is_empty() { @core.text_or(body, "name", "") } else { id }
  if !id.is_empty() {
    match timer_store.get(id) {
      Some(t) => return Some(t)
      None => ()
    }
  }
  if !name.is_empty() {
    for kv in timer_store {
      if kv.1.timer_name == name {
        return Some(kv.1)
      }
    }
  }
  None
}

///|
pub fn[S : @port.TokenStore, P : @port.PermissionProvider] register_timer(
  ctx : @mb.ModuleContext,
  g : @mbguard.Guard[S, P],
) -> Unit raise {
  let save_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let body = @web.json_body(request)
    let timer_name = @core.text_or(body, "timerName", "")
    if timer_name.is_empty() {
      raise @core.MldongError::InvalidParam("timerName 不能为空")
    }
    for kv in timer_store {
      if kv.1.timer_name == timer_name {
        raise @core.MldongError::Business("任务名已存在: " + timer_name)
      }
    }
    let id = @core.next_id().to_string()
    let cron = @core.text_or(body, "cron", "")
    let redis_cron = if cron.is_empty() {
      @core.text_or(body, "redisCron", "")
    } else {
      cron
    }
    // 非法 cron 在写侧就拒（boot2 由 runner 解析时报；moon 无 runner，入口就是这一层）
    timer_check_cron(redis_cron)
    let action_class = @core.text_or(body, "actionClass", "")
    if action_class.is_empty() {
      raise @core.MldongError::InvalidParam("actionClass 不能为空")
    }
    // save 只接受已注册的任务体：不接受用户提交的任意类名/脚本（UC-0511 条款 5）
    if !timer_job_registered(action_class) {
      raise @core.MldongError::InvalidParam("任务体未注册：" + action_class)
    }
    timer_store.set(
      id,
      TimerItem::{
        id,
        timer_name,
        action_class,
        cron,
        redis_cron,
        state: 2,
        remark: @core.text_or(body, "remark", ""),
      },
    )
    @core.ok_data(Json::string(id))
  })
  let remove_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let ids = @core.get_text_array(@web.json_body(request), "ids")
    for id in ids {
      timer_store.remove(id)
    }
    @core.ok_empty()
  })
  let detail_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let body = @web.json_body(request)
    match timer_find(body) {
      Some(t) => @core.ok_data(timer_json(t))
      None => raise timer_not_found(timer_key_of(body))
    }
  })
  let page_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let body = @web.json_body(request)
    let page_num = @core.get_int(body, "pageNum").unwrap_or(1)
    let page_size = @core.get_int(body, "pageSize").unwrap_or(10)
    let keywords = @core.text_or(body, "keywords", "").to_lower()
    let mut all : Array[TimerItem] = []
    for kv in timer_store {
      all.push(kv.1)
    }
    if !keywords.is_empty() {
      all = all.filter(fn(t) { t.timer_name.to_lower().contains(keywords) || t.action_class.to_lower().contains(keywords) })
    }
    let total = all.length()
    let start = (page_num - 1) * page_size
    let rows : Array[Json] = []
    for i in 0..<page_size {
      let idx = start + i
      if idx < total {
        rows.push(timer_json(all[idx]))
      }
    }
    @core.ok_page(page_num, page_size, total, rows)
  })
  // stop/start 同码 sys:timer:stop（boot2 注解同款）；start 不真启用就报错，不半启。
  // 已在运行且条目在位 ⇒ changed=false 且不重建调度（重复 start 不重置触发状态）。
  let stop_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let body = @web.json_body(request)
    match timer_find(body) {
      Some(t) => {
        let changed = t.state == 1
        timer_disable(t.id)
        t.state = 2
        @core.ok_data({
          "id": Json::string(t.id),
          "changed": Json::boolean(changed),
          "state": Json::number(t.state.to_double()),
          "redisCron": Json::string(t.redis_cron),
          "msg": Json::string("ok"),
        })
      }
      None => raise timer_not_found(timer_key_of(body))
    }
  })
  let start_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let body = @web.json_body(request)
    match timer_find(body) {
      Some(t) => {
        let changed = !(t.state == 1 && timer_table_has(t.id))
        timer_enable(t.id, t.action_class, t.redis_cron)
        t.state = 1
        @core.ok_data({
          "id": Json::string(t.id),
          "changed": Json::boolean(changed),
          "state": Json::number(t.state.to_double()),
          "redisCron": Json::string(t.redis_cron),
          "msg": Json::string("ok"),
        })
      }
      None => raise timer_not_found(timer_key_of(body))
    }
  })
  // update：准备（解析/校验/找任务）全在写入之前——非法 cron 与未知任务都不得先改再报
  let update_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let body = @web.json_body(request)
    match timer_find(body) {
      Some(t) => {
        let remark = @core.text_or(body, "remark", "")
        let redis_cron = @core.text_or(body, "redisCron", "")
        if !redis_cron.is_empty() {
          timer_check_cron(redis_cron)
        }
        let mut rescheduled = false
        if !redis_cron.is_empty() && redis_cron != t.redis_cron {
          if t.state == 1 {
            timer_update_cron(t.id, redis_cron)
            rescheduled = true
          }
          t.redis_cron = redis_cron
        }
        if !remark.is_empty() {
          t.remark = remark
        }
        @core.ok_data({
          "id": Json::string(t.id),
          "rescheduled": Json::boolean(rescheduled),
          "state": Json::number(t.state.to_double()),
          "redisCron": Json::string(t.redis_cron),
          "msg": Json::string("ok"),
        })
      }
      None => raise timer_not_found(timer_key_of(body))
    }
  })
  // reset：只按显式 ids（空清单 → 99999999，不扩为全量）；cron/redisCron/remark 回代码默认，
  // 启停状态不变（运行态按默认 cron 重排，停止态下一次 start 才开始）
  let reset_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let body = @web.json_body(request)
    let ids = @core.get_text_array(body, "ids")
    if ids.is_empty() {
      raise @core.MldongError::InvalidParam("空清单不会扩大为全量重置")
    }
    // 预检：去重后逐个确认存在；清单含未知任务 ⇒ 整单不写入
    let seen : Map[String, Bool] = Map([])
    let targets : Array[TimerItem] = []
    for id in ids {
      if seen.get(id) is None {
        let _ = seen.set(id, true)
        match timer_store.get(id) {
          Some(t) => targets.push(t)
          None => raise timer_not_found(id)
        }
      }
    }
    let items : Array[Json] = []
    let mut success_count = 0
    for t in targets {
      let rescheduled = t.state == 1 && t.redis_cron != t.cron
      let mut ok = true
      if rescheduled {
        timer_update_cron(t.id, t.cron) catch {
          _ => ok = false
        }
      }
      if ok {
        t.redis_cron = t.cron
        t.remark = t.timer_name
        success_count = success_count + 1
      }
      items.push({
        "id": Json::string(t.id),
        "success": Json::boolean(ok),
        "rescheduled": Json::boolean(ok && rescheduled),
        "state": Json::number(t.state.to_double()),
        "redisCron": Json::string(t.redis_cron),
      })
    }
    @core.ok_data({
      "total": Json::number(targets.length().to_double()),
      "successCount": Json::number(success_count.to_double()),
      "failCount": Json::number((targets.length() - success_count).to_double()),
      "items": Json::array(items),
    })
  })
  // executeImmediate：真跑一次并等执行边界；未知任务/作业体失败都明确报错，
  // 不以 code=0 表达"什么都没做"
  let exec_handler : @mb.Handler = @web.wrap(async fn(request) -> Json raise @core.MldongError {
    let body = @web.json_body(request)
    match timer_find(body) {
      Some(t) => {
        let started = @date.now_millis()
        timer_run_now(t.action_class) catch {
          e => raise @core.MldongError::InvalidParam("任务执行失败：" + @core.MldongError::message(e))
        }
        let cost = @date.now_millis() - started
        @core.ok_data({
          "id": Json::string(t.id),
          "executed": Json::boolean(true),
          "reason": Json::string(""),
          "costMs": Json::number(cost.to_double()),
        })
      }
      None => raise timer_not_found(timer_key_of(body))
    }
  })
  g.post(ctx, "/sys/timer/save", save_handler)
  g.post(ctx, "/sys/timer/remove", remove_handler)
  g.post(ctx, "/sys/timer/detail", detail_handler)
  g.post(ctx, "/sys/timer/page", page_handler)
  g.post(ctx, "/sys/timer/stop", stop_handler)
  g.post(ctx, "/sys/timer/start", start_handler)
  g.post(ctx, "/sys/timer/update", update_handler)
  g.post(ctx, "/sys/timer/reset", reset_handler)
  g.post(ctx, "/sys/timer/executeImmediate", exec_handler)
}

///|
/// timer 权限码片段（stop/start 双端点共用 sys:timer:stop——boot2 注解同款）
pub fn timer_policy() -> @guard.RoutePolicy {
  @guard.RoutePolicy::new()
    .rule(@guard.RouteRule::make("/sys/timer/save", ["sys:timer:save"]))
    .rule(@guard.RouteRule::make("/sys/timer/remove", ["sys:timer:remove"]))
    .rule(@guard.RouteRule::make("/sys/timer/detail", ["sys:timer:detail"]))
    .rule(@guard.RouteRule::make("/sys/timer/page", ["sys:timer:page"]))
    .rule(@guard.RouteRule::make("/sys/timer/stop", ["sys:timer:stop"]))
    .rule(@guard.RouteRule::make("/sys/timer/start", ["sys:timer:stop"]))
    .rule(@guard.RouteRule::make("/sys/timer/update", ["sys:timer:update"]))
    .rule(@guard.RouteRule::make("/sys/timer/reset", ["sys:timer:reset"]))
    .rule(
      @guard.RouteRule::make("/sys/timer/executeImmediate", ["sys:timer:executeImmediate"]),
    )
}
