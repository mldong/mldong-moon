// 定时作业注册面的装载器实现（spec 5→6 的 `PluginContext.timers`）。
//
// 两段适配，两端都只认自己那套形状：
//   插件侧 —— `@api.PluginTimerJob`（契约包不引 hutool）；
//   调度侧 —— `@sched.Task`（sys 的作业表按 actionClass 存的就是它）。
// 适配器在装配期一次性建好并随作业表存活（`register_timer_job` 存的就是引用，不能是栈上临时件）。
//
// 失败策略：作业体自己的异常在 sched 的 tick 里被忽略（moon-hutool#24.19 与参照同形），
// 所以这里不吞也不包装——作业体负责留痕，装载器不替它决定"这次失败要不要停调度"。

///|
/// 插件作业体 → 调度器任务体
priv struct PluginJobTask {
  job : &@api.PluginTimerJob
}

///|
impl @sched.Task for PluginJobTask with fn execute(self : PluginJobTask) -> Unit {
  self.job.run()
}

///|
priv struct PluginTimerSink {}

///|
impl @api.PluginTimerApi for PluginTimerSink with fn register_job(
  self : PluginTimerSink,
  action_class : String,
  job : &@api.PluginTimerJob,
  default_cron : String,
  enabled : Bool,
) -> Unit {
  let _ = self
  @sysctl.register_plugin_timer_job(
    action_class,
    PluginJobTask::{ job },
    default_cron,
    enabled,
  )
}

///|
/// 装载器发给 `plugin_context` 的定时作业注册面（全进程一个，无状态）。
pub fn timer_sink() -> &@api.PluginTimerApi {
  PluginTimerSink::{  }
}
