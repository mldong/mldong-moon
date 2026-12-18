// sys_user_pwd_history 表编解码器 —— 无 is_deleted（物理删），无审计列（契约 §5.3.6 schema）

///|
let user_pwd_history_table : TableCodec[@entity.UserPwdHistory] = TableCodec::{
  name: "sys_user_pwd_history",
  cols: ["id", "user_id", "password", "salt", "create_time"],
  insert_cols: [
    { name: "id", get: fn(h) { L(h.id) } },
    { name: "user_id", get: fn(h) { L(h.user_id) } },
    { name: "password", get: fn(h) { opt_s(h.password) } },
    { name: "salt", get: fn(h) { opt_s(h.salt) } },
    { name: "create_time", get: fn(h) { opt_s(h.create_time) } },
  ],
  update_cols: [],
  from_row: row_history,
  id_of: fn(h) { L(h.id) },
  del_col: None,
  order_col: "id",
}

///|
fn row_history(r : @moondb.Row) -> @entity.UserPwdHistory {
  {
    id: row_i64(r, "id"),
    user_id: row_i64(r, "user_id"),
    password: row_opt_text(r, "password"),
    salt: row_opt_text(r, "salt"),
    create_time: row_opt_datetime(r, "create_time"),
  }
}
