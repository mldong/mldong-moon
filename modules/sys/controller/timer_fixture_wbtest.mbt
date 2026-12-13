// timer_fixture / 插件注册口的白盒尺子：
//   · remark 三档与计划秒点是纯函数，跨栈契约的解析口径在这里钉死；
//   · register_plugin_timer_job 是"插件声明 → 管理面条目 + 调度表"的唯一入口，
//     启用/停用两档都要能读出（默认停用不许偷偷进调度表）。

///|
/// 测试用作业体（只数触发次数）
priv struct WbPluginJob {
  hits : Array[Int32]
}

///|
impl @sched.Task for WbPluginJob with fn execute(self : WbPluginJob) -> Unit {
  self.hits[0] = self.hits[0] + 1
}

///|
test "timer_fixture：remark 三种形状与计划秒点解析" {
  assert_eq(timer_fixture_config("TP-abc;mode=block;hold=18"), ("TP-abc", "block", 18))
  assert_eq(timer_fixture_config("TP-abc;mode=fail"), ("TP-abc", "fail", 0))
  assert_eq(timer_fixture_config("TP-abc"), ("TP-abc", "success", 0))
  // 非法 hold 不炸整条执行，按 0 处理
  assert_eq(timer_fixture_config("R;mode=block;hold=xx"), ("R", "block", 0))
  // 6 段式首字段是秒；5 段式无秒 ⇒ 0
  assert_eq(timer_fixture_plan_second("3 0/1 * * * ?"), 3)
  assert_eq(timer_fixture_plan_second("17 0/1 * * * ?"), 17)
  assert_eq(timer_fixture_plan_second("0/1 * * * ?"), 0)
  assert_eq(timer_fixture_plan_second(""), 0)
}

///|
async test "register_plugin_timer_job：enabled 进调度表，disabled 只留条目" {
  let hits : Array[Int32] = [0]
  register_plugin_timer_job("wb.plugin.on", WbPluginJob::{ hits }, "0 0/5 * * * ?", true)
  assert_true(timer_job_registered("wb.plugin.on"))
  assert_true(timer_table_has("wb.plugin.on"))
  assert_eq(timer_store.get("wb.plugin.on").unwrap().state, 1)
  let hits2 : Array[Int32] = [0]
  register_plugin_timer_job("wb.plugin.off", WbPluginJob::{ hits: hits2 }, "0 0/5 * * * ?", false)
  assert_true(timer_job_registered("wb.plugin.off"))
  assert_false(timer_table_has("wb.plugin.off"))
  assert_eq(timer_store.get("wb.plugin.off").unwrap().state, 2)
  // 立即执行走手动档：两条都能真跑到作业体
  timer_run_now("wb.plugin.on") catch {
    e => fail("立即执行失败: \{@core.MldongError::message(e)}")
  }
  timer_run_now("wb.plugin.off") catch {
    e => fail("立即执行失败: \{@core.MldongError::message(e)}")
  }
  assert_eq(hits[0], 1)
  assert_eq(hits2[0], 1)
  // 清理（测试不动别的用例的状态）
  timer_disable("wb.plugin.on")
  timer_store.remove("wb.plugin.on")
  timer_store.remove("wb.plugin.off")
}
