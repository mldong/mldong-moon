// 登录默认首页（HOME_PATH_CONFIG）纯函数单测：层级 用户 > 岗位 > 部门 > 角色、
// 同层数组顺序、同维度 OR、跨维度 AND、仅直属部门、非法路径跳过、defaultHomePath。全部不连库。

///|
test "is_valid_home_path 边界" {
  assert_true(is_valid_home_path("/dsh/console"))
  assert_true(is_valid_home_path("/"))
  assert_true(is_valid_home_path("  /portal  "))
  assert_false(is_valid_home_path(""))
  assert_false(is_valid_home_path("dsh/console"))
  assert_false(is_valid_home_path("//evil.com"))
  assert_false(is_valid_home_path("https://evil.com"))
  assert_false(is_valid_home_path("/a b"))
  assert_false(is_valid_home_path("/a\\b"))
  assert_false(is_valid_home_path("/a\r\nb"))
  assert_false(is_valid_home_path("/" + "a".repeat(256)))
}

///|
test "resolve_home_path 层级与顺序" {
  let cfg =
    #|{
    #|  "defaultHomePath": "/portal",
    #|  "rules": [
    #|    { "name": "ops-role", "homePath": "/role/ops", "roles": ["dsh_ops"] },
    #|    { "name": "ops-dept", "homePath": "/dept/hq", "depts": ["hq"] },
    #|    { "name": "ops-post", "homePath": "/post/manager", "posts": ["manager"], "roles": ["dsh_ops"] },
    #|    { "name": "alice", "homePath": "/user/alice", "users": ["alice"] },
    #|    { "name": "portal-role", "homePath": "/portal/account", "roles": ["dsh_portal"] },
    #|    { "name": "role-or", "homePath": "/role/or", "roles": ["dsh_admin", "dsh_ops"] },
    #|    { "name": "bad-path", "homePath": "https://evil.com", "users": ["bob"] },
    #|    { "name": "empty-rule", "homePath": "/empty" }
    #|  ]
    #|}
  assert_eq(
    resolve_home_path("alice", ["dsh_ops"], "hq", "manager", cfg),
    Some("/user/alice"),
  )
  assert_eq(
    resolve_home_path("u1", ["dsh_ops"], "hq", "manager", cfg),
    Some("/post/manager"),
  )
  assert_eq(
    resolve_home_path("u2", ["other"], "hq", "manager", cfg),
    Some("/dept/hq"),
  )
  assert_eq(
    resolve_home_path("u3", ["dsh_ops"], "hq", "", cfg),
    Some("/dept/hq"),
  )
  assert_eq(
    resolve_home_path("u4", ["dsh_ops", "dsh_portal"], "", "", cfg),
    Some("/role/ops"),
  )
  assert_eq(
    resolve_home_path("u5", ["dsh_portal"], "", "", cfg),
    Some("/portal/account"),
  )
  assert_eq(
    resolve_home_path("u6", ["dsh_admin"], "", "", cfg),
    Some("/role/or"),
  )
  assert_eq(resolve_home_path("bob", [], "", "", cfg), Some("/portal"))
  assert_eq(
    resolve_home_path("nobody", ["guest"], "other", "", cfg),
    Some("/portal"),
  )
  assert_eq(
    resolve_home_path(" alice ", [" dsh_ops "], "", "", cfg),
    Some("/user/alice"),
  )
}

///|
test "resolve_home_path 非法/空配置/直属部门" {
  assert_eq(resolve_home_path("alice", ["dsh_ops"], "hq", "manager", ""), None)
  assert_eq(
    resolve_home_path("alice", ["dsh_ops"], "hq", "manager", "   "),
    None,
  )
  assert_eq(
    resolve_home_path("alice", ["dsh_ops"], "hq", "manager", "{not-json"),
    None,
  )
  assert_eq(
    resolve_home_path("alice", ["dsh_ops"], "hq", "manager", "[1,2]"),
    None,
  )
  assert_eq(
    resolve_home_path(
      "nobody",
      [],
      "",
      "",
      "{\"defaultHomePath\":\"//evil\",\"rules\":[]}",
    ),
    None,
  )
  assert_eq(
    resolve_home_path(
      "x",
      ["dsh_ops"],
      "",
      "",
      "{\"rules\":[{\"homePath\":\"/ops\",\"roles\":[\"dsh_ops\"]}]}",
    ),
    Some("/ops"),
  )
  assert_eq(
    resolve_home_path(
      "x",
      [],
      "",
      "",
      "{\"rules\":[{\"homePath\":\"/ops\",\"roles\":[\"dsh_ops\"]}]}",
    ),
    None,
  )
}
