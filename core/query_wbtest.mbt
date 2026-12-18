// parse_order_by 白名单行为（UC-0430 排序契约）——白盒测试

///|
test "parse_order_by 正常解析 + desc 方向" {
  let orders = parse_order_by({ "orderBy": "sort desc, id" })
  assert_eq(orders.length(), 2)
  assert_eq(orders[0].0, "sort")
  assert_eq(orders[0].1, true)
  assert_eq(orders[1].0, "id")
  assert_eq(orders[1].1, false)
}

///|
test "parse_order_by 白名单：注入串整段静默丢弃" {
  let orders = parse_order_by({ "orderBy": "sort;drop table sys_dict" })
  assert_eq(orders.length(), 0)
}

///|
test "parse_order_by camel 列名 snake 化 + 缺省正序" {
  let orders = parse_order_by({ "orderBy": "createTime" })
  assert_eq(orders.length(), 1)
  assert_eq(orders[0].0, "create_time")
  assert_eq(orders[0].1, false)
}

///|
/// searchKeys camelCase → snake_case（框架前端/契约 runner 传 camel 列名；UC-0115 实测）
test "parse_keywords_with_raw：searchKeys camel→snake + 回落" {
  let (kw, keys) = parse_keywords_with_raw("mtest", "userName,realName", default_search_keys=["t.real_name"])
  assert_eq(kw, "mtest")
  assert_eq(keys, ["user_name", "real_name"])
  let (_, snake) = parse_keywords_with_raw("mtest", "user_name", default_search_keys=["t.real_name"])
  assert_eq(snake, ["user_name"])
  let (_, fallback) = parse_keywords_with_raw("mtest", "", default_search_keys=["t.real_name"])
  assert_eq(fallback, ["t.real_name"])
  let (_, empty) = parse_keywords_with_raw("", "userName")
  assert_eq(empty, [])
}
