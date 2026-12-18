// 口令安全纯计算件单测：配置解析容错、强度明细、默认密码判定、状态计算边界、
// 拦截白名单、时间解析。全部不连库。

///|
test "PWD_CONFIG 解析：空串/非法 JSON/非对象 → None；缺字段回落默认" {
  assert_true(parse_pwd_config("") is None)
  assert_true(parse_pwd_config("   ") is None)
  assert_true(parse_pwd_config("{") is None)
  assert_true(parse_pwd_config("not json") is None)
  assert_true(parse_pwd_config("[1,2]") is None)
  assert_true(parse_pwd_config("\"str\"") is None)
  let cfg = match parse_pwd_config("{}") {
    Some(c) => c
    None => abort("empty object must parse")
  }
  assert_true(cfg.strength_enabled)
  assert_eq(cfg.min_length, 8)
  assert_eq(cfg.required_classes, 3)
  assert_eq(cfg.max_repeat, 5)
  assert_true(cfg.forbid_username)
  assert_eq(cfg.max_age_days, 90)
  assert_eq(cfg.warn_days, 7)
  assert_eq(cfg.history_count, 1)
  assert_eq(cfg.fail_limit, 5)
  assert_eq(cfg.lock_minutes, 30)
  assert_true(cfg.login_pwd_enabled)
  assert_true(cfg.login_pwd_exempt_accounts.is_empty())
  assert_true(cfg.login_pwd_exempt_roles.is_empty())
}

///|
test "PWD_CONFIG 解析：字段类型错/越界逐字段回落默认" {
  let cfg = match parse_pwd_config(
    "{\"strengthEnabled\":\"false\",\"minLength\":0,\"minLength2\":1,\"requiredClasses\":9,\"maxRepeat\":-1,\"forbidUsername\":\"yes\",\"maxAgeDays\":\"x\",\"warnDays\":2.5,\"historyCount\":3,\"failLimit\":\"4\",\"lockMinutes\":0,\"loginPwdEnabled\":\"off\",\"loginPwdExemptAccounts\":[\"admin\",7,true],\"loginPwdExemptRoles\":\"nope\"}",
  ) {
    Some(c) => c
    None => abort("object must parse")
  }
  assert_true(!cfg.strength_enabled)
  assert_eq(cfg.min_length, 8)
  assert_eq(cfg.required_classes, 3)
  assert_eq(cfg.max_repeat, 5)
  assert_true(cfg.forbid_username)
  assert_eq(cfg.max_age_days, 90)
  assert_eq(cfg.warn_days, 7)
  assert_eq(cfg.history_count, 3)
  assert_eq(cfg.fail_limit, 4)
  assert_eq(cfg.lock_minutes, 30)
  assert_true(cfg.login_pwd_enabled)
  assert_eq(cfg.login_pwd_exempt_accounts, ["admin", "7", "true"])
  assert_true(cfg.login_pwd_exempt_roles.is_empty())
}

///|
test "强度校验：开关关闭/空密码/长度/字符类别" {
  let cfg = PwdConfig::default_config()
  let cfg_off = PwdConfig::{ ..cfg, strength_enabled: false }
  assert_true(check_strength("a", "u", cfg_off) is None)
  assert_eq(check_strength("", "u", cfg), Some("密码不能为空"))
  assert_true(check_strength("abc", "u", cfg).unwrap().contains("长度不少于8位"))
  assert_true(check_strength("abcdefgh", "u", cfg).unwrap().contains("至少3种"))
  assert_true(check_strength("Abcdefg1", "u", cfg) is None)
  assert_true(check_strength("Abcdef1h", "u", cfg) is None)
}

///|
test "强度校验：连续重复上限与 maxRepeat=0" {
  let cfg = PwdConfig::default_config()
  // 6 连 A（长度 8、四类 3）只报重复一条
  assert_eq(check_strength("AAAAAAa1", "u", cfg), Some("连续重复字符不得超过5个"))
  let no_repeat = PwdConfig::{ ..cfg, max_repeat: 0 }
  assert_true(check_strength("AAAAAAa1", "u", no_repeat) is None)
  // 恰好 5 连不报
  assert_true(check_strength("AAAAAa1!", "u", cfg) is None)
}

///|
test "强度校验：含用户名与反向包含、多条「；」拼接" {
  let cfg = PwdConfig::default_config()
  assert_eq(check_strength("xxadmin1A!", "admin", cfg), Some("密码不能包含用户名"))
  // 反向包含：用户名包含密码（"admin" ⊃ "dmi"）
  assert_true(check_strength("dmi", "admin", cfg).unwrap().contains("密码不能包含用户名"))
  // 长度 + 类别 + 含用户名三条拼接
  let detail = check_strength("aaadmin", "admin", cfg).unwrap()
  assert_true(detail.contains("；"))
  assert_true(detail.contains("长度不少于8位"))
  assert_true(detail.contains("密码不能包含用户名"))
  let off = PwdConfig::{ ..cfg, forbid_username: false }
  assert_true(check_strength("xxadmin1A!", "admin", off) is None)
}

///|
test "默认密码比对：盐缺失按空串、密文缺失恒 false" {
  let salt = "abcd1234"
  assert_true(is_default_password(Some(md5_hex("123456\{salt}")), Some(salt), "123456"))
  assert_true(is_default_password(Some(md5_hex("123456")), None, "123456"))
  assert_true(!is_default_password(Some(md5_hex("654321\{salt}")), Some(salt), "123456"))
  assert_true(!is_default_password(None, Some(salt), "123456"))
  assert_true(is_default_password(Some(md5_hex("abc\{salt}")), Some(salt), "abc"))
}

///|
test "状态计算：未启用/非密码登录/超管 → 恒 false/false/null" {
  let cfg = PwdConfig::default_config()
  let now = 1767225600L
  let none = PwdStatus::none()
  let s1 = compute_pwd_status(None, None, false, None, true, "123456", None, now)
  assert_true(!s1.must_change && !s1.expired && s1.warn_expire is None)
  let s2 = compute_pwd_status(None, None, false, None, false, "123456", Some(cfg), now)
  assert_true(!s2.must_change && !s2.expired && s2.warn_expire is None)
  let salt = "abcd1234"
  let hash = md5_hex("123456\{salt}")
  let s3 = compute_pwd_status(Some(hash), Some(salt), true, None, true, "123456", Some(cfg), now)
  assert_true(!s3.must_change && !s3.expired && s3.warn_expire is None)
  let _ = none
}

///|
test "状态计算：默认密码优先于有效期（mustChange 且不计 expired）" {
  let cfg = PwdConfig::default_config()
  let now = 1767225600L
  let salt = "abcd1234"
  let hash = md5_hex("123456\{salt}")
  // pwd_update_time 为空（从未更换）也优先判默认密码
  let s = compute_pwd_status(Some(hash), Some(salt), false, None, true, "123456", Some(cfg), now)
  assert_true(s.must_change)
  assert_true(!s.expired)
  assert_true(s.warn_expire is None)
}

///|
test "状态计算：有效期与提醒边界（自然日差、0 值语义）" {
  let cfg = PwdConfig::default_config()
  // 2026-01-01 00:00:00 UTC = 1767225600；90 天前 = 2025-10-03（1767225600 - 90*86400）
  let salt = "abcd1234"
  let old_hash = md5_hex("Strong@1\{salt}")
  // pwd_update_time 为空 → 已过期
  let s0 = compute_pwd_status(Some(old_hash), Some(salt), false, None, true, "123456", Some(cfg), 1767225600L)
  assert_true(s0.expired && !s0.must_change)
  // 恰好 90 天 → 过期
  let t90 = format_unix_utc(1767225600L - 90L * 86400L)
  let s90 = compute_pwd_status(Some(old_hash), Some(salt), false, Some(t90), true, "123456", Some(cfg), 1767225600L)
  assert_true(s90.expired)
  // 86 天 → warnExpire = 4
  let t86 = format_unix_utc(1767225600L - 86L * 86400L)
  let s86 = compute_pwd_status(Some(old_hash), Some(salt), false, Some(t86), true, "123456", Some(cfg), 1767225600L)
  assert_true(!s86.expired && !s86.must_change)
  assert_eq(s86.warn_expire, Some(4))
  // 82 天 → 提醒区外
  let t82 = format_unix_utc(1767225600L - 82L * 86400L)
  let s82 = compute_pwd_status(Some(old_hash), Some(salt), false, Some(t82), true, "123456", Some(cfg), 1767225600L)
  assert_true(!s82.expired && s82.warn_expire is None)
  // 同日不同时刻 → 0 天差（自然日差）
  let t_same = format_unix_utc(1767225600L - 86399L)
  let s_same = compute_pwd_status(Some(old_hash), Some(salt), false, Some(t_same), true, "123456", Some(cfg), 1767225600L)
  assert_true(!s_same.expired && s_same.warn_expire is None)
  // maxAgeDays=0 → 不限制
  let no_age = PwdConfig::{ ..cfg, max_age_days: 0 }
  let s_noage = compute_pwd_status(Some(old_hash), Some(salt), false, None, true, "123456", Some(no_age), 1767225600L)
  assert_true(!s_noage.expired && s_noage.warn_expire is None)
  // warnDays=0 → 不提醒
  let no_warn = PwdConfig::{ ..cfg, warn_days: 0 }
  let s_nowarn = compute_pwd_status(Some(old_hash), Some(salt), false, Some(t86), true, "123456", Some(no_warn), 1767225600L)
  assert_true(!s_nowarn.expired && s_nowarn.warn_expire is None)
}

///|
test "强制改密拦截白名单 7 条" {
  for p in [
    "/sys/user/updatePwd",
    "/sys/logout",
    "/sys/user/info",
    "/sys/user/permCode",
    "/sys/user/updateInfo",
    "/sys/user/updateAvatar",
    "/sys/getSm2PublicKey",
  ] {
    assert_true(is_change_allowed_path(p), msg=p)
  }
  assert_true(is_change_allowed_path("/sys/user/updatePwd?redirect=/home"))
  assert_true(is_change_allowed_path("sys/user/info"))
  assert_true(!is_change_allowed_path("/sys/user/page"))
  assert_true(!is_change_allowed_path(""))
  assert_true(!is_change_allowed_path("/sys/login"))
}

///|
test "时间解析与 extra 键值投影" {
  assert_eq(parse_datetime_secs("2026-01-01 00:00:00"), 1767225600L)
  assert_eq(parse_datetime_secs("2026-01-01 12:00:00"), 1767268800L)
  assert_eq(parse_datetime_secs("2024-02-29 00:00:00"), 1709164800L)
  assert_eq(parse_datetime_secs("bad"), 0L)
  assert_eq(parse_datetime_secs("2026-01-01"), 0L)
  let none = PwdStatus::none()
  assert_true(pwd_extra_kvs(none).is_empty())
  let must = PwdStatus::{ must_change: true, expired: false, warn_expire: None }
  assert_eq(pwd_extra_kvs(must), [(MARK_MUST_CHANGE, "true")])
  let warn = PwdStatus::{ must_change: false, expired: false, warn_expire: Some(4) }
  assert_eq(pwd_extra_kvs(warn), [(MARK_WARN_EXPIRE, "4")])
  let both = PwdStatus::{ must_change: true, expired: true, warn_expire: Some(3) }
  assert_eq(
    pwd_extra_kvs(both),
    [(MARK_MUST_CHANGE, "true"), (MARK_EXPIRED, "true"), (MARK_WARN_EXPIRE, "3")],
  )
}
