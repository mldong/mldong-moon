// E14 · 流程任务到期提醒（wf.timeout）—— 插件注册进 sys 调度表的定时作业。
//
// 语义（owner 2026-12-12 拍板）：
//   · 到期**提醒**默认做：扫 wf_process_task 里 task_state=10（进行中）且 expire_time<=NOW()
//     的任务，给处理人发一条站内信（biz_type=wf_task，便于未读计数分组与跳转）。
//   · 到期**自动同意**默认关：`MLDONG_WF_TIMEOUT_AUTO_APPROVE=1/true/yes` 才启用，
//     走引擎 processTask/execute（submitType=1 AGREE，operator=任务处理人），
//     与人工点「同意」同一条链路（不是绕过引擎改表）。
//   · 同一任务在一个进程生命周期里只提醒一次（发信成功后才记账）。重启会重发一轮——
//     台账表不在本插件名下（wf_* 归引擎），不为一格去重状态改库面。
//
// 为什么在插件侧：表属引擎（wf_*），读写都必须经过引擎的仓储/供数面；sys 只提供
// 「作业注册 + 调度」两件事，插件不碰 sys 表，sys 也不认识 wf_*。

///|
/// 管理面/触发面用的 actionClass（与 /sys/timer 的对外标识同一个键）
pub const WF_TIMEOUT_ACTION : String = "wf.timeout"

///|
/// 代码声明的默认表达式：每分钟第 0 秒扫一轮（到期判定是分钟级，不需要更密）
pub const WF_TIMEOUT_CRON : String = "0 0/1 * * * ?"

///|
/// 自动同意开关（缺省关）
fn wf_timeout_auto_approve() -> Bool {
  match @env.get_env_var("MLDONG_WF_TIMEOUT_AUTO_APPROVE") {
    Some(v) => {
      let s = v.to_lower()
      s == "1" || s == "true" || s == "yes"
    }
    None => false
  }
}

///|
fn row_i64_of(row : @moondb.Row, col : String) -> Int64? {
  match row.by_name(col) {
    Some(@moondb.Int64(n)) => Some(n)
    Some(@moondb.Int(n)) => Some(n.to_int64())
    Some(@moondb.Double(d)) => Some(d.to_int64())
    Some(@moondb.Text(s)) => @core.parse_i64_lenient(s)
    _ => None
  }
}

///|
fn row_str_of(row : @moondb.Row, col : String) -> String {
  match row.by_name(col) {
    Some(@moondb.Text(s)) => s
    Some(@moondb.Int64(n)) => n.to_string()
    Some(@moondb.Int(n)) => n.to_string()
    _ => ""
  }
}

///|
/// wf.timeout 作业体：一次 = 一轮扫描。失败只留痕，不抛出（调度循环不因单轮失败停摆）。
/// **通知对象取 `wf_process_task_actor`**：进行中任务的 `operator` 列为空（引擎在办理后才回填），
/// 当前可办人全在 actor 表（含候选人/会签成员）；拿 operator 发信会全员收不到。
priv struct WfTimeoutJob {
  repo : @jrepo.MysqlRepository
  ctx : @spi.Ctx[@jrepo.MysqlRepository, @jrepo.MysqlRepository]
  messages : &@api.PluginMessageApi
  auto_approve : Bool
  notified : Map[String, Bool]
}

///|
impl @api.PluginTimerJob for WfTimeoutJob with fn run(self : WfTimeoutJob) -> Unit {
  let rows = try {
    let conn = self.repo.open_raw()
    let rows = @jrepo.q(
      conn,
      "SELECT t.id, t.process_instance_id, t.display_name, DATE_FORMAT(t.expire_time, '%Y-%m-%d %H:%i:%s') AS expire_text, a.actor_id AS actor_id FROM wf_process_task t JOIN wf_process_task_actor a ON a.process_task_id = t.id WHERE t.task_state = 10 AND t.expire_time IS NOT NULL AND t.expire_time <= NOW() ORDER BY t.expire_time ASC LIMIT 100",
      [],
    )
    @client.MysqlConn::close(conn)
    rows
  } catch {
    e => {
      println("[jeeflow] wf.timeout 扫描失败: \{e.message()}")
      return
    }
  }
  if rows.is_empty() {
    return
  }
  println("[jeeflow] wf.timeout 到期任务 \{rows.length()} 条")
  for row in rows {
    let task_id = match row_i64_of(row, "id") {
      Some(v) => v
      None => continue
    }
    // 去重键 = 任务 × 参与人：会签/候选多人时每人各收一条，同一对不重复发
    let operator = row_str_of(row, "actor_id")
    let key = "\{task_id.to_string()}:\{operator}"
    if self.notified.get(key) is Some(_) {
      continue
    }
    let display = row_str_of(row, "display_name")
    let expire_text = row_str_of(row, "expire_text")
    let instance_id = row_i64_of(row, "process_instance_id").unwrap_or(0L)
    let uid = @core.parse_i64_lenient(operator)
    match uid {
      None =>
        // 自动任务（operator=flow.auto 等）没有可通知的自然人：记一笔在册（operator 不会再变），
        // 避免每分钟重复刷同一行日志
        {
          println("[jeeflow] wf.timeout 跳过非自然人任务 \{key} operator=\{operator}")
          self.notified.set(key, true)
        }
      Some(receiver) => {
        let title = "流程任务已超时：\{display}"
        let content = "任务「\{display}」（任务 \{task_id.to_string()}，实例 \{instance_id.to_string()}）已于 \{expire_text} 到期，请尽快处理。"
        self.messages.send({
          title,
          content: Some(content),
          msg_type: 1,
          biz_type: "wf_task",
          biz_id: Some(task_id),
          receiver_user_id: receiver,
          url: Some("/wf/todo"),
        }) catch {
          e => {
            println("[jeeflow] wf.timeout 提醒发送失败 task=\{key}: \{@core.MldongError::message(e)}")
            continue
          }
        }
        self.notified.set(key, true)
        if self.auto_approve {
          self.auto_approve_task(task_id, operator)
        }
      }
    }
  }
}

///|
/// 自动同意：与前端「同意」同一条引擎链路（processTask/execute，submitType=1）。
/// 失败只留痕：一次自动同意失败不该让后续到期任务全部不提醒。
async fn WfTimeoutJob::auto_approve_task(
  self : WfTimeoutJob,
  task_id : Int64,
  operator : String,
) -> Unit {
  let r = self.repo.new_request()
  let f = @facade.Facade::make(self.ctx.for_request(r, r))
  let args : Map[String, Json] = Map([])
  args["processTaskId"] = @jf.number_of(task_id)
  args["operator"] = @jf.string_of(operator)
  args["submitType"] = @jf.number_of(1L)
  args["tf_approvalComment"] = @jf.string_of("超时自动同意")
  let out = f.flow("processTask/execute", args) catch {
    e => {
      println("[jeeflow] wf.timeout 自动同意失败 task=\{task_id.to_string()}: \{e}")
      return
    }
  }
  match @jf.get_i64(out, "code") {
    Some(0L) => println("[jeeflow] wf.timeout 自动同意 task=\{task_id.to_string()}")
    Some(code) => {
      let msg = @jf.get_str(out, "msg").unwrap_or("")
      println(
        "[jeeflow] wf.timeout 自动同意被拒 task=\{task_id.to_string()} code=\{code.to_string()} msg=\{msg}",
      )
    }
    None => ()
  }
}
