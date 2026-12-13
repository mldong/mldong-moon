// timer 夹具 —— UC-0511~0514 专项验收的共用探针作业（跨栈同一份契约，见
// docs/contract-tests/base/05-消息短信定时任务.md §「夹具契约」）。
//
// 为什么放在产品进程里而不是工装侧：判据是"**action 真被执行过**"，只能由被执行的那段代码
// 留下独立副作用；HTTP 200、管理链写的时间戳都不算证据。13 栈同法，夹具就是一枚受控作业体。
//
// 契约形状（逐字，勿改）：
//   对外标识 timerFixtureProbe；行为经 remark="<轮次>;mode=<success|fail|block>;hold=<秒>" 下发；
//   副作用写 Redis mldong_timer_fixture:{轮次}:{序号}（TTL 900s，紧凑 JSON，
//   含 round/task/process/trigger/planCron/planSecond/executedAt/result/seq）；
//   释放阻塞 = 工装直写 mldong_timer_release:{轮次}。
//   **轮次身份在准入时刻定稿**：进来先读一次 remark，之后管理面怎么改都不影响本次记录
//   （在途重排那一格就靠这条：阻塞中 update/reset，释放后仍写出原轮次那一条）。
//
// 开关：MLDONG_TIMER_FIXTURE_ENABLED（1/true/yes 开，缺省关）。关着时本作业不注册、也不进
// timer 表——与 boot4 的 timer-fixture-enabled 同口径：生产不放一个能被外部触发的写库探针。

///|
const TIMER_FIXTURE_TASK : String = "timerFixtureProbe"

///|
/// 代码声明的默认表达式（探针常量，跨栈逐字一致；非零秒是刻意的——靠它区分
/// "按秒真调度"与"每分钟 0 秒的粗粒度伪调度"）
const TIMER_FIXTURE_CRON : String = "3 0/1 * * * ?"

///|
let timer_fixture_seq : Ref[Int] = Ref(0)

///|
/// 夹具开关（env 三件之外的唯一旋钮；缺省关）
pub fn timer_fixture_enabled() -> Bool {
  match @env.get_env_var("MLDONG_TIMER_FIXTURE_ENABLED") {
    Some(v) => {
      let s = v.to_lower()
      s == "1" || s == "true" || s == "yes"
    }
    None => false
  }
}

///|
/// remark 解析：`<轮次>[;mode=<success|fail|block>][;hold=<秒>]`
fn timer_fixture_config(remark : String) -> (String, String, Int) {
  let parts = remark.split(";").collect()
  let round = if parts.length() > 0 { parts[0].trim().to_owned() } else { "" }
  let mut mode = "success"
  let mut hold = 0
  for i in 1..<parts.length() {
    let piece = parts[i]
    match piece.split_once("=") {
      Some((k, v)) =>
        if k.trim() == "mode" && !v.trim().is_empty() {
          mode = v.trim().to_owned()
        } else if k.trim() == "hold" {
          hold = @string.from_str(v.trim()) catch { _ => 0 }
        }
      None => ()
    }
  }
  (round, mode, hold)
}

///|
/// 计划秒点：cron 首字段是秒（6 段式）；5 段式无秒 ⇒ 0
fn timer_fixture_plan_second(plan_cron : String) -> Int {
  let fields = plan_cron.split(" ").filter(fn(f) { !f.is_empty() }).collect()
  if fields.length() < 6 {
    return 0
  }
  let head = fields[0]
  let digits = StringBuilder()
  for ch in head {
    if ch >= '0' && ch <= '9' {
      digits.write_char(ch)
    } else {
      break
    }
  }
  @string.from_str(digits.to_string()) catch { _ => 0 }
}

///|
async fn timer_fixture_connect() -> @redis.RedisClient? {
  let cfg = @core.RedisConfig::from_env()
  let client = (if cfg.password.is_empty() {
    @redis.connect(cfg.host, port=cfg.port, db=cfg.db)
  } else {
    @redis.connect(cfg.host, port=cfg.port, password=cfg.password, db=cfg.db)
  }) catch {
    e => {
      println("[timer] 夹具写回失败：Redis 连接不可用 \{e}")
      return None
    }
  }
  Some(client)
}

///|
/// 一次夹具执行。`trigger` = cron / manual（由注册时的两枚任务体断言，作业体自己看不到触发源）。
async fn timer_fixture_execute(trigger : String) -> Unit {
  if !timer_fixture_enabled() {
    println("[timer] 夹具作业被触发但 MLDONG_TIMER_FIXTURE_ENABLED 未开，跳过")
    return
  }
  // 准入时刻定稿：本轮配置只读这一次
  let (round, mode, hold) = match timer_store.get(TIMER_FIXTURE_TASK) {
    Some(item) => timer_fixture_config(item.remark)
    None => ("", "success", 0)
  }
  let plan_cron = match timer_store.get(TIMER_FIXTURE_TASK) {
    Some(item) => item.redis_cron
    None => ""
  }
  let client = match timer_fixture_connect() {
    Some(c) => c
    None => return
  }
  // 阻塞档：等释放键，或 hold 秒到点。轮询用事件循环睡眠——不占 CPU，也不阻塞 HTTP。
  if mode == "block" {
    let deadline = @date.now_millis() + hold.to_int64() * 1000L
    let release_key = "mldong_timer_release:\{round}"
    while @date.now_millis() < deadline {
      let released = match client.get(release_key) {
        Ok(_) => true
        _ => false
      }
      if released {
        break
      }
      @async.sleep(300)
    }
  }
  let result = if mode == "fail" { "fail" } else { "success" }
  timer_fixture_seq.val = timer_fixture_seq.val + 1
  let seq = timer_fixture_seq.val
  let executed_at = @date.to_rfc3339_local(@date.now_millis()).unwrap_or("")
  if !round.is_empty() {
    let record : Json = {
      "round": Json::string(round),
      "task": Json::string(TIMER_FIXTURE_TASK),
      "process": Json::string("moon-wasm"),
      "trigger": Json::string(trigger),
      "planCron": Json::string(plan_cron),
      "planSecond": Json::number(timer_fixture_plan_second(plan_cron).to_double()),
      "executedAt": Json::string(executed_at),
      "result": Json::string(result),
      "seq": Json::number(seq.to_double()),
    }
    let key = "mldong_timer_fixture:\{round}:\{seq}"
    let _ = client.setex(key, "900", record.stringify())
  }
  client.close()
  println("[timer] 夹具触发 trigger=\{trigger} round=\{round} mode=\{mode} result=\{result}")
}
