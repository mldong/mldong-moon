// 单配置端点路由分类与编码/判权纯函数守卫（2026-12-21 UC-0117 二期 moon 落点）。
// by_convention=false 下未列 rule/未 exempt 的端点 resolve 即 LoginOnly——那是兜底语义，
// 不能拿它当分类依据：两条单配置端点必须显式登记进 config_login_only_paths()；
// 且「仅登录」要钉到判决层：匿名一律 NotLogin、普通登录用户（零权限码）不被 99990406 静态拦截
// （动态判权在处理器内按 code 派生 sys:config:{slug} 完成，纯函数换算由本文件钉死）。

///|
/// 供数探针：只数次数、恒回空权限——「普通登录用户」的权限面就是零码
priv struct CfgProbe {
  mut calls : Int
}

///|
let cfg_probe : CfgProbe = { calls: 0 }

///|
priv struct CfgEmptyPerms {}

///|
impl @port.PermissionProvider for CfgEmptyPerms with fn get_permissions(
  _self,
  _login_id,
  _device,
  _extra,
) {
  cfg_probe.calls += 1
  []
}

///|
impl @port.PermissionProvider for CfgEmptyPerms with fn get_roles(
  _self,
  _login_id,
  _device,
  _extra,
) {
  cfg_probe.calls += 1
  []
}

///|
impl @port.PermissionProvider for CfgEmptyPerms with fn is_super_admin(
  _self,
  _login_id,
  _device,
  _extra,
) {
  cfg_probe.calls += 1
  false
}

///|
/// 与 main 同口径：合并后关推导（by_convention=false）再判
fn cfg_policy() -> @guard.RoutePolicy {
  let p = config_policy()
  p.by_convention = false
  p
}

///|
/// 假请求：只喂两个闭包（取路径、取头）——moonback Request 包外造不出，判决层这够用
fn cfg_req(path : String, token : String?) -> @guard.RequestFns {
  let fns : @guard.RequestFns = {
    path: fn() { path },
    header: fn(name) { if name == "Authorization" { token } else { None } },
  }
  fns
}

///|
/// 既有权限码端点（config_policy 里的 5 条 rule；不得豁免、不得进仅登录清单）
fn cfg_perm_code_paths() -> Map[String, String] {
  {
    "/sys/config/save": "sys:config:save",
    "/sys/config/remove": "sys:config:remove",
    "/sys/config/update": "sys:config:update",
    "/sys/config/detail": "sys:config:detail",
    "/sys/config/page": "sys:config:page",
  }
}

///|
test "CC1 单配置两端点已显式登记进仅登录清单（不得靠 by_convention 兜底）" {
  let paths = config_login_only_paths()
  for p in ["/sys/config/singleDetail", "/sys/config/singleUpdate"] {
    assert_true(paths.contains(p), msg="\{p} 缺登记进 config_login_only_paths()")
  }
  // 整份清单＝2 条（现役全集；新增/摘除端点必须同步这里，守卫才是有齿的）
  assert_eq(paths.length(), 2)
  // 仅登录清单不得混进权限码端点（那五条有 rule 管）
  for k, _ in cfg_perm_code_paths() {
    assert_false(paths.contains(k), msg="\{k} 是权限码端点，不得进仅登录清单")
  }
  // 公开配置走 exempt，不属于仅登录面
  assert_false(paths.contains("/sys/config/public"), msg="公开端点走 exempt，不得进仅登录清单")
}

///|
test "CC2 路由分类逐条对齐：仅登录 → LoginOnly，权限码 → Guarded，公开 → Public" {
  let pol = cfg_policy()
  // policy 形状钉死：五条 rule + 一条 exempt，多一条少一条都是漂移
  assert_eq(pol.rule_count(), 5)
  assert_eq(pol.exempt.length(), 1)
  assert_eq(pol.exempt[0], "/sys/config/public")
  for p in config_login_only_paths() {
    assert_true(pol.resolve(p) is @guard.LoginOnly, msg="\{p} 应为仅登录")
    assert_false(pol.resolve(p) is @guard.Public, msg="\{p} 不得被豁免面吞掉")
  }
  for k, v in cfg_perm_code_paths() {
    match pol.resolve(k) {
      @guard.Guarded(rule) => assert_eq(rule.perms, [v])
      _ => fail("\{k} 应挂权限码 \{v}")
    }
  }
  assert_true(pol.resolve("/sys/config/public") is @guard.Public)
}

///|
/// 判决层：单配置两端点匿名一律 NotLogin（≠ 放行），普通登录用户（零权限码）
/// 放行进业务且不被 99990406 静态拦截；对照权限码端点必须问业务并拒绝
async test "CC3 判决层：匿名拒绝，普通登录用户放行且不问业务" {
  let auth = @app.TokenAuth::new(
    "wb-cfg",
    @app.TokenConfig::default(),
    @mem.MemoryStore::new("wb-cfg"),
    CfgEmptyPerms::{},
    @style.opaque_style(),
  )
  let pol = cfg_policy()
  let token = auth.login("u1", device="pc").token
  cfg_probe.calls = 0
  for p in ["/sys/config/singleDetail", "/sys/config/singleUpdate"] {
    let anon = try {
      let _ = @mbguard.decide(auth, pol, cfg_req(p, None))
      "放行"
    } catch {
      err => err.message()
    }
    assert_eq(anon, "not login: AbsentToken", msg="\{p} 匿名请求必须被拒")
    match @mbguard.decide(auth, pol, cfg_req(p, Some(token))) {
      None => fail("\{p} 已登录应有主体")
      Some(principal) => assert_eq(principal.login_id, "u1")
    }
  }
  // 普通登录用户（零权限码）通过两端点＝不被 99990406 拦；判决层取过一次登录快照即可
  assert_true(cfg_probe.calls > 0, msg="登录判定应取过业务供数")
  // 对照：权限码端点对零码用户必须问业务并拒绝（判权链是活的）
  let denied = try {
    let _ = @mbguard.decide(auth, pol, cfg_req("/sys/config/page", Some(token)))
    "放行"
  } catch {
    err => err.message()
  }
  assert_eq(denied, "no permission: sys:config:page")
}

///|
test "CC4 配置编码格式校验（^[A-Z][A-Z0-9_]*$）" {
  for good in [
    "A",
    "PWD_CONFIG",
    "SSO_CONFIG",
    "PWD_ENABLED",
    "HOME_PATH_CONFIG",
    "A1_B2_",
  ] {
    assert_true(config_code_valid(good), msg="\{good} 应合法")
  }
  for bad in [
    "",
    "pwd_config",
    "Pwd_Config",
    "sys:config:pwd-config",
    "PWD-CONFIG",
    "1ABC",
    "_ABC",
    " PWD_CONFIG",
    "PWD CONFIG",
    "配置",
  ] {
    assert_false(config_code_valid(bad), msg="\{bad} 应非法")
  }
}

///|
test "CC5 编码 → slug / 权限码换算（前后端共享约定）" {
  assert_eq(config_code_slug("PWD_CONFIG"), "pwd-config")
  assert_eq(config_code_slug("SSO_CONFIG"), "sso-config")
  assert_eq(config_code_slug("PWD_ENABLED"), "pwd-enabled")
  assert_eq(config_code_slug("A"), "a")
  assert_eq(config_code_slug("A1_B2_"), "a1-b2-")
  assert_eq(config_single_perm_code("PWD_CONFIG"), "sys:config:pwd-config")
  assert_eq(config_single_perm_code("SSO_CONFIG"), "sys:config:sso-config")
  assert_eq(config_single_perm_code("HOME_PATH_CONFIG"), "sys:config:home-path-config")
}
