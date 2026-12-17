// SSO 自动建号仓储扩展 —— UserDao 的 mobilePhone 查询与用户+角色事务插入。

///|
pub impl @dao.UserDao for UserRepository with fn find_by_mobile_phone(self, mobile_phone) {
  self.base.find_one(@core.where_().eq("mobile_phone", S(mobile_phone)))
}

///|
pub impl @dao.UserDao for UserRepository with fn insert_with_roles(self, u, role_ids) {
  let pairs : Array[@core.SetPair] = []
  for c in user_table.insert_cols {
    pairs.push(@core.SetPair::{ col: c.name, val: (c.get)(u) })
  }
  let (sql, params) = @core.build_insert("sys_user", pairs)
  let conn = open_conn(self.base.config)
  try {
    tx_begin(conn)
  } catch {
    e => {
      close_conn(conn)
      raise @core.MldongError::Internal("sso create begin: " + e.message())
    }
  }
  errdefer {
    try {
      @async.protect_from_cancel(async fn() {
        try {
          tx_rollback(conn)
        } catch {
          _ => ()
        }
        close_conn(conn)
      })
    } catch {
      _ => ()
    }
  }
  let _ = x(conn, sql, to_db_values(params))
  for role_id in role_ids {
    let _ = x(
      conn,
      "INSERT INTO sys_user_role (id, user_id, role_id) VALUES (?, ?, ?)",
      [@moondb.Int64(@core.next_id()), @moondb.Int64(u.id), @moondb.Int64(role_id)],
    )
  }
  try {
    tx_commit(conn)
  } catch {
    e => raise @core.MldongError::Internal("sso create commit: " + e.message())
  }
  conn.close()
}
