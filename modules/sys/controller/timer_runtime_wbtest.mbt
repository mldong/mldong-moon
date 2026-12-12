// timer_runtime 的白盒尺子：不碰 HTTP，只钉"表操作 ↔ 作业注册表"这一层。
// 调度循环本身（scheduler_start 的等待/对齐）不在这里测——那是 moon-hutool/sched
// 自己的契约（其 sched_test 用假时钟覆盖了到点/不到点/连喂两次），本层只接线。

///|
priv struct WbJob {
  hits : Array[Int32]
}

///|
impl @sched.Task for WbJob with fn execute(self : WbJob) -> Unit {
  self.hits[0] = self.hits[0] + 1
}

///|
async test "timer_runtime：启用/幂等/坏 cron 保旧/停用/立即执行" {
  let hits : Array[Int32] = [0]
  register_timer_job("wb.timer", WbJob::{ hits })
  assert_true(timer_job_registered("wb.timer"))
  // 启用
  timer_enable("wb-1", "wb.timer", "0 0 12 * * ?") catch {
    e => fail("启用失败: \{@core.MldongError::message(e)}")
  }
  // 重复启用是幂等空操作（表里按 id 去重）
  timer_enable("wb-1", "wb.timer", "0 0 12 * * ?") catch {
    e => fail("重复启用不该报错: \{@core.MldongError::message(e)}")
  }
  // 运行中改表达式
  timer_update_cron("wb-1", "0 30 12 * * ?") catch {
    e => fail("改表达式失败: \{@core.MldongError::message(e)}")
  }
  // 坏 cron：明确报错（旧表达式保持，不半更新）
  let rejected = try {
    timer_update_cron("wb-1", "not a cron")
    false
  } catch {
    _ => true
  }
  assert_true(rejected)
  // 停用后改表达式是空操作（不在表里）
  timer_disable("wb-1")
  timer_update_cron("wb-1", "0 0 13 * * ?") catch {
    e => fail("停用后改表达式应是空操作: \{@core.MldongError::message(e)}")
  }
  // 立即执行真跑一次
  timer_run_now("wb.timer") catch {
    e => fail("立即执行失败: \{@core.MldongError::message(e)}")
  }
  assert_eq(hits[0], 1)
}

///|
async test "timer_runtime：未注册的任务体在启用/立即执行两处都敢报错" {
  let enabled = try {
    timer_enable("wb-2", "wb.notRegistered", "0 0 12 * * ?")
    false
  } catch {
    _ => true
  }
  assert_true(enabled)
  let ran = try {
    timer_run_now("wb.notRegistered")
    false
  } catch {
    _ => true
  }
  assert_true(ran)
}

///|
test "timer_runtime：cron 预校验只解析不登记，空串放行" {
  timer_check_cron("") catch {
    e => fail("空串不该报错: \{@core.MldongError::message(e)}")
  }
  timer_check_cron("0 0 12 * * ?") catch {
    e => fail("合法 cron 被拒: \{@core.MldongError::message(e)}")
  }
  let bad = try {
    timer_check_cron("bad cron")
    false
  } catch {
    _ => true
  }
  assert_true(bad)
}
