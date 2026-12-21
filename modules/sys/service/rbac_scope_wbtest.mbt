test "merge_role_menu_ids non-super filters own and keeps existing unauthorized" {
  let merged = merge_role_menu_ids([10L, 20L], [10L], [20L, 30L], false)
  assert_eq(merged, [10L, 20L, 30L])
}

test "merge_role_menu_ids super allows all and dedupes" {
  let merged = merge_role_menu_ids([10L, 20L, 20L], [10L], [20L], true)
  assert_eq(merged, [10L, 20L])
}
