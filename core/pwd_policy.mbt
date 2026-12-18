// 口令安全（密码策略）核心 —— 纯计算件（零 web/ORM 依赖），语义对齐 13 栈统一契约
// （hub docs/2026-12-17-mldong-password-policy-plan.md §5）与 Java 参考实现。
// 承载：PWD_ENABLED/PWD_CONFIG 配置解析（13 字段、非法降级）、错误码 10041023~10041029、
// 强度校验（长度/四类字符/连续重复/含用户名，明细「；」拼接）、默认密码比对、
// 登录口令状态计算（默认密码优先 → 必改；超管/非密码登录豁免）、强制改密拦截白名单 7 条。
// 关闭态旁路由调用方（service 层按 PWD_ENABLED 短路）；本件只做规则本身。

///|
pub const PWD_ENABLED_KEY : String = "PWD_ENABLED"

///|
pub const PWD_CONFIG_KEY : String = "PWD_CONFIG"

///|
/// 会话 extra 标记键（登录写入/改密清除；中间件与投影共用）
pub const MARK_MUST_CHANGE : String = "mustChangePwd"

///|
pub const MARK_EXPIRED : String = "pwdExpired"

///|
pub const MARK_WARN_EXPIRE : String = "warnExpire"

///|
pub const CODE_MUST_CHANGE : Int = 10041023

///|
pub const CODE_EXPIRED : Int = 10041024

///|
pub const CODE_WEAK : Int = 10041025

///|
pub const CODE_IN_HISTORY : Int = 10041026

///|
pub const CODE_TEMP_LOCKED : Int = 10041027

///|
pub const CODE_LOGIN_DISABLED : Int = 10041028

///|
pub const CODE_CONFIG_INVALID : Int = 10041029

///|
pub const MSG_MUST_CHANGE : String = "密码为初始默认密码，请先修改密码"

///|
pub const MSG_EXPIRED : String = "密码已超过有效期，请修改密码"

///|
pub const MSG_WEAK : String = "密码不满足强度要求"

///|
pub const MSG_IN_HISTORY : String = "新密码与近期使用过的密码相同"

///|
pub const MSG_TEMP_LOCKED : String = "登录失败次数过多，账号已临时锁定"

///|
pub const MSG_LOGIN_DISABLED : String = "当前环境未启用密码登录，请使用其他登录方式"

///|
pub const MSG_CONFIG_INVALID : String = "口令安全配置无效"

///|
pub const MSG_DEFAULT_PASSWORD : String = "密码不能设置为系统默认密码"

///|
/// 新旧密码相同（契约既有码 10000004，文案对齐 Java SysErrEnum.USER_PWD_REPEAT）
pub const CODE_PWD_REPEAT : Int = 10000004

///|
pub const MSG_PWD_REPEAT : String = "新密码与原密码相同，请检查newPassword参数"

///|
/// 已登录但强制改密时的放行面（与免登录白名单是两套东西，勿混）——契约 §5.3.3
let change_allowed_paths : Array[String] = [
  "/sys/user/updatePwd",
  "/sys/logout",
  "/sys/user/info",
  "/sys/user/permCode",
  "/sys/user/updateInfo",
  "/sys/user/updateAvatar",
  "/sys/getSm2PublicKey",
]

///|
/// 强制改密拦截白名单判定：剥 query、归一前导斜杠后精确比对（对齐 C# IsChangeAllowedPath）
pub fn is_change_allowed_path(path : String) -> Bool {
  if path.is_empty() {
    return false
  }
  let clean : String = match path.split_once("?") {
    Some((p, _)) => p.to_owned()
    None => path
  }
  let normalized = if clean.has_prefix("/") { clean } else { "/" + clean }
  change_allowed_paths.contains(normalized)
}

///|
/// PWD_CONFIG 策略参数（扁平顶层 camelCase，字段语义逐条对应 ling-q-hub 16 条参数）
pub(all) struct PwdConfig {
  mut strength_enabled : Bool
  mut min_length : Int
  mut required_classes : Int
  mut max_repeat : Int
  mut forbid_username : Bool
  mut max_age_days : Int
  mut warn_days : Int
  mut history_count : Int
  mut fail_limit : Int
  mut lock_minutes : Int
  mut login_pwd_enabled : Bool
  mut login_pwd_exempt_accounts : Array[String]
  mut login_pwd_exempt_roles : Array[String]
}

///|
/// 默认配置（与契约 §5.1 种子 JSON 逐字段一致）
pub fn PwdConfig::default_config() -> PwdConfig {
  {
    strength_enabled: true,
    min_length: 8,
    required_classes: 3,
    max_repeat: 5,
    forbid_username: true,
    max_age_days: 90,
    warn_days: 7,
    history_count: 1,
    fail_limit: 5,
    lock_minutes: 30,
    login_pwd_enabled: true,
    login_pwd_exempt_accounts: [],
    login_pwd_exempt_roles: [],
  }
}

///|
/// 宽松布尔读（JSON 布尔或 "true"/"false" 字符串；其余回落默认）
fn parse_bool(m : Map[String, Json], key : String, default : Bool) -> Bool {
  match m.get(key) {
    Some(True) => true
    Some(False) => false
    Some(String(s)) =>
      match s.trim().to_owned().to_lower() {
        "true" => true
        "false" => false
        _ => default
      }
    _ => default
  }
}

///|
/// 整数读（数字需整值、字符串需整数字面量；越界/非法回落默认；min/max 校验失败回落默认）
fn parse_int(m : Map[String, Json], key : String, default : Int, min : Int, max : Int) -> Int {
  let value : Int? = match m.get(key) {
    Some(Number(n, ..)) => {
      let as_int = n.to_int()
      if n == as_int.to_double() {
        Some(as_int)
      } else {
        None
      }
    }
    Some(String(s)) =>
      try {
        Some(@string.parse_int(s.trim().to_owned()))
      } catch {
        _ => None
      }
    _ => None
  }
  match value {
    Some(v) => if v < min || v > max { default } else { v }
    None => default
  }
}

///|
/// 字符串数组读（非数组回落空；元素收字符串，数字/布尔转原文）
fn parse_str_list(m : Map[String, Json], key : String) -> Array[String] {
  let out : Array[String] = []
  match m.get(key) {
    Some(Array(items)) =>
      for it in items {
        let text = match it {
          String(s) => s.trim().to_owned()
          Number(n, ..) => n.to_string()
          True => "true"
          False => "false"
          _ => ""
        }
        if !text.is_empty() {
          out.push(text)
        }
      }
    _ => ()
  }
  out
}

///|
/// 解析 PWD_CONFIG：空串/非法 JSON/非对象 → None（读取侧按未启用处理并 warn，不阻断登录）；
/// 对象字段类型错/越界逐字段回落默认（契约 §5.1 容错口径）
pub fn parse_pwd_config(raw : String) -> PwdConfig? {
  if raw.trim().to_owned().is_empty() {
    return None
  }
  let root = @json.parse(raw) catch {
    _ => return None
  }
  match root {
    Object(m) => {
      let cfg = PwdConfig::default_config()
      cfg.strength_enabled = parse_bool(m, "strengthEnabled", cfg.strength_enabled)
      cfg.min_length = parse_int(m, "minLength", cfg.min_length, 1, 128)
      cfg.required_classes = parse_int(m, "requiredClasses", cfg.required_classes, 0, 4)
      cfg.max_repeat = parse_int(m, "maxRepeat", cfg.max_repeat, 0, 2147483647)
      cfg.forbid_username = parse_bool(m, "forbidUsername", cfg.forbid_username)
      cfg.max_age_days = parse_int(m, "maxAgeDays", cfg.max_age_days, 0, 2147483647)
      cfg.warn_days = parse_int(m, "warnDays", cfg.warn_days, 0, 2147483647)
      cfg.history_count = parse_int(m, "historyCount", cfg.history_count, 0, 2147483647)
      cfg.fail_limit = parse_int(m, "failLimit", cfg.fail_limit, 0, 2147483647)
      cfg.lock_minutes = parse_int(m, "lockMinutes", cfg.lock_minutes, 1, 2147483647)
      cfg.login_pwd_enabled = parse_bool(m, "loginPwdEnabled", cfg.login_pwd_enabled)
      cfg.login_pwd_exempt_accounts = parse_str_list(m, "loginPwdExemptAccounts")
      cfg.login_pwd_exempt_roles = parse_str_list(m, "loginPwdExemptRoles")
      Some(cfg)
    }
    _ => None
  }
}

///|
/// 密码强度校验（对齐 Java PasswordPolicyUtil/C# CheckStrength）：不满足返回明细（「；」拼接），
/// 满足返回 None。长度按 UTF-16 码元计数（Java String.length 同口径）。
/// maxRepeat=0 不检查；forbidUsername 含反向包含（用户名包含密码同样拒绝）。
pub fn check_strength(password : String, user_name : String, cfg : PwdConfig) -> String? {
  if !cfg.strength_enabled {
    return None
  }
  if password.is_empty() {
    return Some("密码不能为空")
  }
  let errs : Array[String] = []
  if password.length() < cfg.min_length {
    errs.push("长度不少于\{cfg.min_length}位")
  }
  let mut has_lower = false
  let mut has_upper = false
  let mut has_digit = false
  let mut has_special = false
  let mut max_run = 0
  let mut run = 0
  let mut prev : Char? = None
  for ch in password {
    if ch >= 'a' && ch <= 'z' {
      has_lower = true
    } else if ch >= 'A' && ch <= 'Z' {
      has_upper = true
    } else if ch >= '0' && ch <= '9' {
      has_digit = true
    } else {
      has_special = true
    }
    match prev {
      Some(p) => if p == ch { run = run + 1 } else { run = 1 }
      None => run = 1
    }
    prev = Some(ch)
    if run > max_run {
      max_run = run
    }
  }
  let classes = (if has_lower { 1 } else { 0 }) +
    (if has_upper { 1 } else { 0 }) +
    (if has_digit { 1 } else { 0 }) +
    (if has_special { 1 } else { 0 })
  if classes < cfg.required_classes {
    errs.push("需包含大写字母、小写字母、数字、特殊符号中至少\{cfg.required_classes}种")
  }
  if cfg.max_repeat > 0 && max_run > cfg.max_repeat {
    errs.push("连续重复字符不得超过\{cfg.max_repeat}个")
  }
  if cfg.forbid_username && !user_name.is_empty() {
    if password.contains(user_name) || user_name.contains(password) {
      errs.push("密码不能包含用户名")
    }
  }
  if errs.is_empty() {
    None
  } else {
    Some(errs.join("；"))
  }
}

///|
/// 密文是否系统默认密码（md5(defaultPassword + salt) == hash；盐缺失按空串哈希，对齐 C#）
pub fn is_default_password(
  password_hash : String?,
  salt : String?,
  default_password : String,
) -> Bool {
  match password_hash {
    None => false
    Some(hash) => {
      let salt_used = match salt {
        Some(s) => s
        None => ""
      }
      md5_hex("\{default_password}\{salt_used}") == hash
    }
  }
}

///|
/// 登录口令状态（登录响应三字段 + 会话标记的投影来源）
pub(all) struct PwdStatus {
  must_change : Bool
  expired : Bool
  warn_expire : Int?
}

///|
pub fn PwdStatus::none() -> PwdStatus {
  { must_change: false, expired: false, warn_expire: None }
}

///|
/// 自然日差（对齐 Java DateUtil.betweenDay / C# (now.Date - update.Date).Days 取整）：
/// 两时刻分别截到 UTC 日期再取整天差绝对值（未来时间戳也按正向差处理，同 C# abs）。
fn natural_day_diff(update_secs : Int64, now_secs : Int64) -> Int {
  let update_days = update_secs / 86400L
  let now_days = now_secs / 86400L
  let diff = now_days - update_days
  (if diff < 0L { -diff } else { diff }).to_int()
}

///|
/// 登录口令状态计算（契约 §5.3.2 第 6 步）：
/// 未启用（cfg=None）/非密码登录/超管 → 恒 false/false/null；
/// 默认密码优先 → mustChange=true；否则 maxAgeDays>0 时按自然日差判过期/临期提醒；
/// pwd_update_time 为空视为已过期。0 值语义：maxAgeDays=0 不限、warnDays=0 不提醒。
pub fn compute_pwd_status(
  password_hash : String?,
  salt : String?,
  super_admin : Bool,
  pwd_update_time : String?,
  pwd_login : Bool,
  default_password : String,
  cfg : PwdConfig?,
  now_secs : Int64,
) -> PwdStatus {
  match cfg {
    None => PwdStatus::none()
    Some(c) => {
      if !pwd_login || super_admin {
        PwdStatus::none()
      } else if is_default_password(password_hash, salt, default_password) {
        { must_change: true, expired: false, warn_expire: None }
      } else if c.max_age_days > 0 {
        match pwd_update_time {
          None => { must_change: false, expired: true, warn_expire: None }
          Some(t) => {
            let update_secs = parse_datetime_secs(t)
            let days = natural_day_diff(update_secs, now_secs)
            if days >= c.max_age_days {
              { must_change: false, expired: true, warn_expire: None }
            } else if c.warn_days > 0 && days >= c.max_age_days - c.warn_days {
              { must_change: false, expired: false, warn_expire: Some(c.max_age_days - days) }
            } else {
              PwdStatus::none()
            }
          }
        }
      } else {
        PwdStatus::none()
      }
    }
  }
}

///|
/// 状态 → 会话 extra 键值（只写命中项；关闭态/无命中 → 空，投影即 false/false/null）
pub fn pwd_extra_kvs(status : PwdStatus) -> Array[(String, String)] {
  let kvs : Array[(String, String)] = []
  if status.must_change {
    kvs.push((MARK_MUST_CHANGE, "true"))
  }
  if status.expired {
    kvs.push((MARK_EXPIRED, "true"))
  }
  match status.warn_expire {
    Some(n) => kvs.push((MARK_WARN_EXPIRE, n.to_string()))
    None => ()
  }
  kvs
}

///|
/// "yyyy-MM-dd HH:mm:ss" → epoch 秒（UTC；非法/过短 → 0）。
/// 日期部分用 days_from_civil（Howard Hinnant 算法，id_gen.format_unix_utc 的逆）。
pub fn parse_datetime_secs(s : String) -> Int64 {
  if s.length() < 19 {
    return 0L
  }
  let part = (start : Int, len : Int) => {
    let view = s[start:start + len]
    try {
      Some(@string.parse_int(view.to_owned()))
    } catch {
      _ => None
    }
  }
  match (part(0, 4), part(5, 2), part(8, 2), part(11, 2), part(14, 2), part(17, 2)) {
    (Some(y), Some(m), Some(d), Some(hh), Some(mm), Some(ss)) => {
      let y = if m <= 2 { y - 1 } else { y }
      let era = (if y >= 0 { y } else { y - 399 }) / 400
      let yoe = y - era * 400
      let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d - 1
      let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
      let days = era * 146097 + doe - 719468
      (days * 86400 + hh * 3600 + mm * 60 + ss).to_int64()
    }
    _ => 0L
  }
}
