// SSO 纯计算件单测：配置解析、redirect 规则、HS256 签验闭环、错误码分档。

///|
test "SSO 配置解析：空串默认 / 非法 10041013 / TTL 截断" {
  let empty = parse_sso_config("  ")
  assert_eq(empty.system_code, "")
  assert_eq(empty.ticket_ttl_seconds, 60L)
  assert_true(empty.trusted_systems.is_empty())

  let code = try {
    let _ = parse_sso_config("{")
    0
  } catch {
    SsoFail(c, _) => c
  }
  assert_eq(code, 10041013)

  let ttl_bad = try {
    let _ = parse_sso_config("{\"ticketTtlSeconds\":\"60\"}")
    0
  } catch {
    SsoFail(c, _) => c
  }
  assert_eq(ttl_bad, 10041013)

  let cfg = parse_sso_config(
    "{\"systemCode\":\"sys-b\",\"ticketTtlSeconds\":9999,\"trustedSystems\":[{\"code\":\"sys-a\",\"entryUrl\":\"http://a/x\",\"defaultRoleIds\":[\"1\",2],\"defaultDeptId\":\"3\"}]}",
  )
  assert_eq(cfg.system_code, "sys-b")
  assert_eq(cfg.ticket_ttl_seconds, 600L)
  let trusted = cfg.find_trusted_system("sys-a")
  assert_true(trusted is Some(_))
  match trusted {
    Some(t) => {
      assert_true(t.auto_create)
      assert_eq(t.normalized_identity_field(), "userName")
      assert_eq(t.default_role_ids.length(), 2)
    }
    None => abort("trusted missing")
  }
  let trunc = parse_sso_config("{\"ticketTtlSeconds\":90.7}")
  assert_eq(trunc.ticket_ttl_seconds, 90L)
}

///|
test "SSO redirect 仅站内相对路径" {
  assert_eq(validate_sso_redirect(""), "/")
  assert_eq(validate_sso_redirect(" /home?a=1 "), "/home?a=1")
  let bad_code = fn(s : String) -> Int {
    try {
      let _ = validate_sso_redirect(s)
      0
    } catch {
      SsoFail(c, _) => c
    }
  }
  for bad in ["//evil.example/x", "https://evil.example/x", "/a\\b", "/auth/sso/x", "/auth/callback"] {
    assert_eq(bad_code(bad), 10041021)
  }
}

///|
test "SSO 票据签验闭环与错误分档" {
  @env.set_env_var("SSO_VERIFY_KEY_SYS_A", "unit-test-sso-key")
  defer @env.unset_env_var("SSO_VERIFY_KEY_SYS_A")
  let issuer : SsoConfig = {
    system_code: "sys-b",
    ticket_ttl_seconds: 60L,
    trusted_systems: [
      {
        code: "sys-a",
        entry_url: "http://a.example/auth/sso",
        identity_field: "userName",
        auto_create: true,
        default_role_ids: ["1"],
        default_dept_id: "2",
        default_post_id: "",
      },
    ],
  }
  let receiver : SsoConfig = {
    system_code: "sys-a",
    ticket_ttl_seconds: 60L,
    trusted_systems: [
      {
        code: "sys-b",
        entry_url: "http://b.example/auth/sso",
        identity_field: "userName",
        auto_create: true,
        default_role_ids: ["1"],
        default_dept_id: "2",
        default_post_id: "",
      },
    ],
  }
  @env.set_env_var("SSO_VERIFY_KEY_SYS_B", "unit-test-sso-key")
  defer @env.unset_env_var("SSO_VERIFY_KEY_SYS_B")
  let user : SsoUserInfo = {
    user_name: "superAdmin",
    real_name: "超级管理员",
    mobile_phone: "18600000000",
  }
  let res = issue_sso_ticket(true, issuer, user, "sys-a", "/home")
  assert_eq(res.ticket.split(".").collect().length(), 3)
  assert_true(res.url.has_prefix("http://a.example/auth/sso?ticket="))
  assert_true(res.url.has_suffix("redirect=%2Fhome"))
  let now = epoch_secs()
  let verified = verify_sso_ticket(receiver, res.ticket, now)
  assert_eq(verified.claims.iss, "sys-b")
  assert_eq(verified.claims.aud, "sys-a")
  assert_eq(verified.claims.sub, "superAdmin")
  assert_eq(verified.claims.sub_type, "userName")
  assert_true(verified.replay_key.has_prefix("sso:ticket:sys-b:"))
  assert_true(verified.replay_ttl_seconds >= 60L)

  let code_of = fn(ticket : String, t : Int64) -> Int {
    try {
      let _ = verify_sso_ticket(receiver, ticket, t)
      0
    } catch {
      SsoFail(c, _) => c
    }
  }
  assert_eq(code_of("not-a-jwt", now), 10041015)
  assert_eq(code_of(res.ticket, now + 100L), 10041016)
  let parts = res.ticket.split(".").collect()
  let tampered = parts[0].to_owned() + "." + parts[1].to_owned() + "." + parts[2].to_owned() + "A"
  assert_eq(code_of(tampered, now), 10041015)

  // 未知目标 / 非站内跳转 / 关闭态错误码
  let issue_code = fn(enabled : Bool, target : String, redirect : String) -> Int {
    try {
      let _ = issue_sso_ticket(enabled, issuer, user, target, redirect)
      0
    } catch {
      SsoFail(c, _) => c
    }
  }
  assert_eq(issue_code(false, "sys-a", "/"), 10041012)
  assert_eq(issue_code(true, "__none__", "/"), 10041014)
  assert_eq(issue_code(true, "sys-a", "//evil"), 10041021)
}
