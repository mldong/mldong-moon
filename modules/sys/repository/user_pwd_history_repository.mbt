// sys_user_pwd_history MySQL 仓储 —— 口令历史（最近 N 条 / 插入 / 按 id desc 裁剪）

///|
pub(all) struct UserPwdHistoryRepository {
  base : BaseDao[@entity.UserPwdHistory]
}

///|
pub fn UserPwdHistoryRepository::make(config : @core.MysqlConfig) -> UserPwdHistoryRepository {
  { base: { config, table: user_pwd_history_table } }
}

///|
pub impl @dao.UserPwdHistoryDao for UserPwdHistoryRepository with fn recent(self, user_id, limit) {
  let (sql, params) = @core.build_select(
    "sys_user_pwd_history",
    self.base.table.cols,
    @core.where_().eq("user_id", L(user_id)),
    orders=[("id", true)],
    limit=limit,
  )
  let out : Array[@entity.UserPwdHistory] = []
  for r in self.base.query(sql, params) {
    out.push((self.base.table.from_row)(r))
  }
  out
}

///|
pub impl @dao.UserPwdHistoryDao for UserPwdHistoryRepository with fn insert(self, h) {
  self.base.insert(h)
}

///|
pub impl @dao.UserPwdHistoryDao for UserPwdHistoryRepository with fn trim(self, user_id, keep) {
  if keep < 0 {
    return
  }
  // 只留最近 keep 条：删除该用户 id 不在前 keep 大的行（keep=0 → 全删）
  let conn = open_conn(self.base.config)
  errdefer close_conn(conn)
  let _ = x(
    conn,
    "DELETE FROM sys_user_pwd_history WHERE user_id = ? AND id NOT IN (SELECT id FROM (SELECT id FROM sys_user_pwd_history WHERE user_id = ? ORDER BY id DESC LIMIT ?) AS keep_rows)",
    [@moondb.Int64(user_id), @moondb.Int64(user_id), @moondb.Int(keep)],
  )
  conn.close()
}

///|
pub extend UserPwdHistoryRepository with @dao.UserPwdHistoryDao::{ recent, insert, trim }
