// 登录默认首页（HOME_PATH_CONFIG）规则解析：对齐 GoFrame utility/home_path.go 与 Java HomePathUtil。
// 配置项 HOME_PATH_CONFIG（sys_config，非 PUBLIC 前缀，不经 /sys/config/public 暴露）：
// JSON 对象 {defaultHomePath, rules[]}；规则层级按所含最高优先级维度判定：
// users（用户名）> posts（岗位编码）> depts（直属部门编码）> roles（角色编码）；
// 同层按数组顺序首个命中；同维度 OR、跨维度 AND；路径仅允许站内绝对路径。
// 配置缺失 / 非法 / 无命中返回 None（前端回退 preferences.app.defaultHomePath）。

///|
pub const HOME_PATH_CONFIG_KEY : String = "HOME_PATH_CONFIG"

///|
/// 站内绝对路径校验（防开放重定向）：trim 后单 / 开头、非 //、无空白/反斜杠、≤255
pub fn is_valid_home_path(path : String) -> Bool {
  let p = path.trim().to_owned()
  if p.is_empty() || p.length() > 255 {
    return false
  }
  if !p.has_prefix("/") || p.has_prefix("//") {
    return false
  }
  for ch in p {
    if ch == '\\' ||
      ch == ' ' ||
      ch == '\t' ||
      ch == '\n' ||
      ch == '\r' {
      return false
    }
  }
  true
}

///|
fn clean_home_path_list(m : Map[String, Json], key : String) -> Array[String] {
  let out : Array[String] = []
  match m.get(key) {
    Some(Array(items)) =>
      for it in items {
        match it {
          String(s) => {
            let t = s.trim().to_owned()
            if !t.is_empty() {
              out.push(t)
            }
          }
          _ => ()
        }
      }
    _ => ()
  }
  out
}

///|
fn home_path_rule_tier(
  users : Array[String],
  posts : Array[String],
  depts : Array[String],
  roles : Array[String],
) -> Int {
  if users.length() > 0 {
    1
  } else if posts.length() > 0 {
    2
  } else if depts.length() > 0 {
    3
  } else if roles.length() > 0 {
    4
  } else {
    0
  }
}

///|
/// 按 HOME_PATH_CONFIG 计算登录默认首页（层级 用户 > 岗位 > 部门 > 角色；
/// 同层按数组顺序首个命中；同维度 OR、跨维度 AND；仅直属部门）。
pub fn resolve_home_path(
  user_name : String,
  role_codes : Array[String],
  dept_code : String,
  post_code : String,
  raw_config : String,
) -> String? {
  let raw = raw_config.trim().to_owned()
  if raw.is_empty() {
    return None
  }
  let root = @json.parse(raw) catch {
    _ => return None
  }
  let m = match root {
    Object(m) => m
    _ => return None
  }
  let rules : Array[Json] = match m.get("rules") {
    Some(Array(items)) => items
    _ => []
  }
  let name = user_name.trim().to_owned()
  let dept = dept_code.trim().to_owned()
  let post = post_code.trim().to_owned()
  let role_set : Map[String, Bool] = Map([])
  for rc in role_codes {
    let t = rc.trim().to_owned()
    if !t.is_empty() {
      role_set.set(t, true)
    }
  }
  for tier_idx in 0..<4 {
    let tier = tier_idx + 1
    for rule in rules {
      let rm = match rule {
        Object(rm) => rm
        _ => continue
      }
      let users = clean_home_path_list(rm, "users")
      let posts = clean_home_path_list(rm, "posts")
      let depts = clean_home_path_list(rm, "depts")
      let roles = clean_home_path_list(rm, "roles")
      if home_path_rule_tier(users, posts, depts, roles) != tier {
        continue
      }
      let home_path = match rm.get("homePath") {
        Some(String(s)) => s.trim().to_owned()
        _ => continue
      }
      if !is_valid_home_path(home_path) {
        continue
      }
      if users.length() > 0 && !users.contains(name) {
        continue
      }
      if posts.length() > 0 && !posts.contains(post) {
        continue
      }
      if depts.length() > 0 && !depts.contains(dept) {
        continue
      }
      if roles.length() > 0 {
        let mut hit = false
        for r in roles {
          if role_set.contains(r) {
            hit = true
          }
        }
        if !hit {
          continue
        }
      }
      return Some(home_path)
    }
  }
  match m.get("defaultHomePath") {
    Some(String(s)) => {
      let d = s.trim().to_owned()
      if is_valid_home_path(d) {
        return Some(d)
      }
    }
    _ => ()
  }
  None
}
