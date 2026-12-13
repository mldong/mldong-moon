// timer 运行时 —— cron 表达式与触发面都来自 moon-hutool（`cron` / `sched` 两包），
// 这一层只做接线：作业注册表（actionClass → 任务体）、表与调度器单例、
// 以及把 /sys/timer 的管理动作翻译成表操作。
//
// 边界（2026-12-12 口径，写清楚免得下一个人猜）：
//   · 表在进程内存，重启按装配期注册的作业重建；用户 save 的自定义条目重启即失
//     （boot2 的 TimerCache 同样源自 runner bean 注册，语义对齐）。
//   · 一条调度循环是进程生命周期：start/stop 只动表成员，不启停循环。
//   · 多实例不选主：一键栈是单实例；多实例部署时每个实例都会跑自己的表，需另加选主。

///|
/// 作业注册表：`actionClass`（boot2 的类名口径，前端只传字符串）→ 任务体。
/// 装配期注册内置作业；插件要加作业也只能走 `register_timer_job`。
let timer_jobs : Map[String, &@sched.Task] = Map([])

///|
/// 立即执行面：同一 actionClass 的触发源不同（cron / manual），夹具要靠它区分记录里的
/// `trigger`；`register_timer_job` 缺省两档同一枚任务体（业务作业不在乎谁触发）。
let timer_manual_jobs : Map[String, &@sched.Task] = Map([])

///|
/// 调度器单例：一张表 + 一个调度器 + 生产侧默认时钟/时延源（sched #24.15b/#24.16b）。
priv struct TimerRuntime {
  table : @sched.TaskTable
  scheduler : @sched.Scheduler
}

///|
/// 生产侧时延源：sched 的默认件就是 `@async.sleep` 的包装，这里只做一次转手
/// （顶层 `let` 里不能直接写 async 闭包，见 sched_test 的注释）。
async fn timer_sleeper(ms : Int32) -> Unit {
  @sched.default_sleeper(ms)
}

///|
let timer_runtime : TimerRuntime = {
  // cron 首字段就是秒：夹具默认表达式 `3 0/1 * * * ?` 只在那一个秒点触发，
  // 关掉按秒匹配就退化成"每分钟 0 秒"，契约里的同秒判据无从成立。
  let base = @sched.config_default()
  let config = @sched.CronConfig::{ match_second: true, zone: base.zone }
  let table = @sched.table_new()
  {
    table,
    scheduler: @sched.scheduler_new(
      table,
      config,
      @sched.default_clock(),
      timer_sleeper,
    ),
  }
}

///|
/// 注册一个作业体。同名重复注册以最后一次为准（装配期一行一处）。
pub fn register_timer_job(action_class : String, task : &@sched.Task) -> Unit {
  timer_jobs.set(action_class, task)
  timer_manual_jobs.set(action_class, task)
}

///|
/// 分触发源注册（夹具用：cron 与 manual 是两个任务体实例）。
pub fn register_timer_job_with_trigger(
  action_class : String,
  cron_task : &@sched.Task,
  manual_task : &@sched.Task,
) -> Unit {
  timer_jobs.set(action_class, cron_task)
  timer_manual_jobs.set(action_class, manual_task)
}

///|
/// 该 actionClass 有没有任务体（page/detail 之外的自检面用）。
pub fn timer_job_registered(action_class : String) -> Bool {
  timer_jobs.get(action_class) is Some(_)
}

///|
/// 进程生命周期一条：装配期 spawn 一次。之后 start/stop 只动表，不动这条循环。
pub async fn timer_scheduler_loop() -> Unit {
  @sched.scheduler_start(timer_runtime.scheduler)
}

///|
fn timer_table_has(id : String) -> Bool {
  @sched.table_ids(timer_runtime.table).contains(id)
}

///|
/// 启用：把任务登记进表。cron 非法 / 任务体未注册都如实报错——不静默半启用。
pub fn timer_enable(
  id : String,
  action_class : String,
  cron : String,
) -> Unit raise @core.MldongError {
  if timer_table_has(id) {
    return
  }
  let job = match timer_jobs.get(action_class) {
    Some(j) => j
    None => raise @core.MldongError::InvalidParam("任务体未注册: " + action_class)
  }
  @sched.table_add(timer_runtime.table, id, cron, job) catch {
    @sched.SchedError::BadCron(text) =>
      raise @core.MldongError::InvalidParam("cron 表达式不合法: " + text)
    @sched.SchedError::DuplicatedTask(_) => ()
    _ => raise @core.MldongError::InvalidParam("任务登记失败")
  }
}

///|
/// 停用：从表里摘掉（幂等）。
pub fn timer_disable(id : String) -> Unit {
  let _ = @sched.table_remove(timer_runtime.table, id)
}

///|
/// 运行中改表达式：非法 cron 明确报错且旧表达式不动（表里没这条时什么都不做）。
pub fn timer_update_cron(id : String, cron : String) -> Unit raise @core.MldongError {
  if !timer_table_has(id) {
    return
  }
  let _ = @sched.table_update_pattern(timer_runtime.table, id, cron) catch {
    @sched.SchedError::BadCron(text) =>
      raise @core.MldongError::InvalidParam("cron 表达式不合法: " + text)
    _ => false
  }
}

///|
/// 立刻跑一次（executeImmediate）。任务体没注册就报 NotFound——boot2 对不存在的
/// runner 是"不做事"，但那会把"配置错了"读成"跑过了"，这里选择敢报错。
pub async fn timer_run_now(action_class : String) -> Unit raise @core.MldongError {
  match timer_manual_jobs.get(action_class) {
    None => raise @core.MldongError::NotFound("任务体未注册: " + action_class)
    Some(job) =>
      job.execute() catch {
        e => raise @core.MldongError::Internal("任务执行失败: \{e}")
      }
  }
}

///|
/// cron 预校验（save/update 用）：只解析，不登记。空串放行（＝用 redisCron 或暂不启用）。
pub fn timer_check_cron(text : String) -> Unit raise @core.MldongError {
  if text.is_empty() {
    return
  }
  let _ = @cron.cron_of(text) catch {
    _ => raise @core.MldongError::InvalidParam("cron 表达式不合法: " + text)
  }
}

///|
/// 内置探针作业：证明"调度循环真在跑 / executeImmediate 真执行"。
/// 副作用只有一行日志与一个计数（`timer_probe_hits`），不写业务表。
priv struct TimerProbeJob {
  trigger : String
}

///|
impl @sched.Task for TimerProbeJob with fn execute(self : TimerProbeJob) -> Unit {
  timer_fixture_execute(self.trigger)
}

///|
/// 装配期注册内置作业。新增内置作业在这里加一行。
/// 夹具只在 `MLDONG_TIMER_FIXTURE_ENABLED` 打开时注册并进表（缺省关，见 timer_fixture.mbt）。
pub fn register_builtin_timer_jobs() -> Unit {
  if timer_fixture_enabled() {
    register_timer_job_with_trigger(
      TIMER_FIXTURE_TASK,
      TimerProbeJob::{ trigger: "cron" },
      TimerProbeJob::{ trigger: "manual" },
    )
    timer_seed_builtin(TIMER_FIXTURE_TASK, TIMER_FIXTURE_CRON, 2)
  }
}
