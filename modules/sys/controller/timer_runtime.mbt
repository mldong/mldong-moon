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
  let config = @sched.config_default()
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
  match timer_jobs.get(action_class) {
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
  hits : Array[Int32]
}

///|
impl @sched.Task for TimerProbeJob with fn execute(self : TimerProbeJob) -> Unit {
  self.hits[0] = self.hits[0] + 1
  println("[timer] timerFixtureProbe 触发，累计 \{self.hits[0]} 次")
}

///|
let timer_probe_counter : Array[Int32] = [0]

///|
/// 装配期注册内置作业。新增内置作业在这里加一行。
pub fn register_builtin_timer_jobs() -> Unit {
  register_timer_job("timerFixtureProbe", TimerProbeJob::{ hits: timer_probe_counter })
}

///|
/// 探针计数（诊断/走查用）。
pub fn timer_probe_hits() -> Int32 {
  timer_probe_counter[0]
}
