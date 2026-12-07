-- ============================================================================
-- 耗材比例计算器（主子账号团队版 + 一人一策保密算账 + 结算归档 + 私聊/群聊发图）
-- 数据库一键初始化脚本 (v3.0 完整终极版)
-- 适用平台：MemFire Cloud（国内版 Supabase） / Supabase 官方版
-- 使用方法：打开控制台左侧「SQL 编辑器」-> 新建查询 -> 粘贴本文件全部内容 -> 点击「运行 (Run)」
-- 初始主账号：admin    初始密码：admin123 （首次登录 App 后请在设置中修改密码）
-- ============================================================================

-- 清理可能存在的旧版本重载函数签名
DROP FUNCTION IF EXISTS public.rc_save_config(TEXT, JSONB, TEXT, BOOLEAN);
DROP FUNCTION IF EXISTS public.rc_save_config(TEXT, JSONB, TEXT, BOOLEAN, INT, INT);
DROP FUNCTION IF EXISTS public.rc_submit_record(TEXT, JSONB, TEXT);
DROP FUNCTION IF EXISTS public.rc_admin_save_user(TEXT, TEXT, TEXT, TEXT, TEXT, BOOLEAN);
DROP FUNCTION IF EXISTS public.rc_admin_save_user(TEXT, UUID, TEXT, TEXT, TEXT, BOOLEAN);
DROP FUNCTION IF EXISTS public.rc_list_records(TEXT, UUID);
DROP FUNCTION IF EXISTS public.rc_delete_record(TEXT, UUID);
DROP FUNCTION IF EXISTS public.rc_admin_delete_user(TEXT, UUID);

-- 1. 密码哈希辅助函数（使用 PostgreSQL 原生内置 sha256，零外部插件依赖）
CREATE OR REPLACE FUNCTION public.rc_hash_pw(p_salt TEXT, p_password TEXT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT encode(sha256(convert_to(p_salt || '::rc_v3::' || p_password, 'UTF8')), 'hex');
$$;

-- 保留开头的负号。单价、固定值允许为负；比例仍只取数字。
CREATE OR REPLACE FUNCTION public.rc_signed_num(p_text TEXT)
RETURNS NUMERIC
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT coalesce(
    (CASE WHEN left(btrim(coalesce(p_text, '')), 1) = '-' THEN -1 ELSE 1 END)
    * NULLIF(regexp_replace(coalesce(p_text, ''), '[^0-9.]', '', 'g'), '')::numeric,
    0
  );
$$;

-- 2. 创建核心数据表（幂等设计，重复执行安全无损）
CREATE TABLE IF NOT EXISTS public.rc_users (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  username TEXT UNIQUE NOT NULL,
  display_name TEXT NOT NULL,
  role TEXT NOT NULL CHECK (role IN ('admin', 'sub')),
  salt TEXT NOT NULL DEFAULT gen_random_uuid()::text,
  password_hash TEXT NOT NULL,
  is_active BOOLEAN NOT NULL DEFAULT true,
  custom_items JSONB DEFAULT NULL, -- 每个子账号独立的专属项目、单价与比例/固定值配置
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE public.rc_users ADD COLUMN IF NOT EXISTS custom_items JSONB DEFAULT NULL;

CREATE TABLE IF NOT EXISTS public.rc_sessions (
  token TEXT PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES public.rc_users(id) ON DELETE CASCADE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.rc_config (
  id INT PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  presets JSONB NOT NULL,
  active_preset_id TEXT NOT NULL DEFAULT 'preset_default',
  fixed2 BOOLEAN NOT NULL DEFAULT false,
  auto_purge_days INT NOT NULL DEFAULT 30, -- 自动清理已结算旧记录及过期聊天的保留天数（0=仅手动删）
  remind_days INT NOT NULL DEFAULT 3,      -- 未归档导出数据提醒阈值（天）
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE public.rc_config ADD COLUMN IF NOT EXISTS auto_purge_days INT NOT NULL DEFAULT 30;
ALTER TABLE public.rc_config ADD COLUMN IF NOT EXISTS remind_days INT NOT NULL DEFAULT 3;

CREATE TABLE IF NOT EXISTS public.rc_records (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES public.rc_users(id) ON DELETE CASCADE,
  submitter_name TEXT NOT NULL,
  preset_name TEXT NOT NULL,
  biz_date TEXT NOT NULL DEFAULT to_char(now() AT TIME ZONE 'Asia/Shanghai', 'YYYY-MM-DD'),
  note TEXT NOT NULL DEFAULT '',
  lines JSONB NOT NULL,
  total_raw NUMERIC(18, 6) NOT NULL DEFAULT 0,
  total_ratio NUMERIC(18, 6) NOT NULL DEFAULT 0,
  is_settled BOOLEAN NOT NULL DEFAULT false, -- 结算状态：false=待结算，true=已结算
  settled_at TIMESTAMPTZ DEFAULT NULL,
  exported_at TIMESTAMPTZ DEFAULT NULL,      -- 主账号归档导出时间戳
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE public.rc_records ADD COLUMN IF NOT EXISTS biz_date TEXT NOT NULL DEFAULT to_char(now() AT TIME ZONE 'Asia/Shanghai', 'YYYY-MM-DD');
ALTER TABLE public.rc_records ADD COLUMN IF NOT EXISTS is_settled BOOLEAN NOT NULL DEFAULT false;
ALTER TABLE public.rc_records ADD COLUMN IF NOT EXISTS settled_at TIMESTAMPTZ DEFAULT NULL;
ALTER TABLE public.rc_records ADD COLUMN IF NOT EXISTS exported_at TIMESTAMPTZ DEFAULT NULL;

-- 聊天消息表（支持全员工作群 group 与一对一私聊 dm，支持文字与压缩图片）
CREATE TABLE IF NOT EXISTS public.rc_messages (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  room_type TEXT NOT NULL CHECK (room_type IN ('group', 'dm')),
  sender_id UUID NOT NULL REFERENCES public.rc_users(id) ON DELETE CASCADE,
  sender_name TEXT NOT NULL,
  receiver_id UUID REFERENCES public.rc_users(id) ON DELETE CASCADE,
  msg_type TEXT NOT NULL CHECK (msg_type IN ('text', 'image')),
  content TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_rc_messages_created ON public.rc_messages(created_at DESC);

-- 聊天已读进度表（用于精准计算未读红点）
CREATE TABLE IF NOT EXISTS public.rc_chat_reads (
  user_id UUID NOT NULL REFERENCES public.rc_users(id) ON DELETE CASCADE,
  peer_key TEXT NOT NULL, -- 'group' 或对方 user_id 文本
  last_read_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, peer_key)
);

-- 3. 开启行级安全 (RLS) 并锁死外部直接读写数据表（仅允许通过下方受控安全函数访问）
ALTER TABLE public.rc_users ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.rc_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.rc_config ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.rc_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.rc_messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.rc_chat_reads ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.rc_users FROM anon, authenticated;
REVOKE ALL ON TABLE public.rc_sessions FROM anon, authenticated;
REVOKE ALL ON TABLE public.rc_config FROM anon, authenticated;
REVOKE ALL ON TABLE public.rc_records FROM anon, authenticated;
REVOKE ALL ON TABLE public.rc_messages FROM anon, authenticated;
REVOKE ALL ON TABLE public.rc_chat_reads FROM anon, authenticated;

-- 4. 插入默认主账号 (admin / admin123) 与默认模板参数
DO $$
DECLARE
  v_salt TEXT := gen_random_uuid()::text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.rc_users WHERE username = 'admin') THEN
    INSERT INTO public.rc_users (username, display_name, role, salt, password_hash, is_active)
    VALUES ('admin', '管理员', 'admin', v_salt, public.rc_hash_pw(v_salt, 'admin123'), true);
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.rc_config WHERE id = 1) THEN
    INSERT INTO public.rc_config (id, presets, active_preset_id, fixed2, auto_purge_days, remind_days)
    VALUES (
      1,
      '[
        {
          "id": "preset_default",
          "name": "默认模板",
          "items": [
            {"id": "item_dao", "name": "刀", "price": "2954", "mode": "fixed", "fixedVal": "300", "ratio": "10"},
            {"id": "item_guan", "name": "管", "price": "2400", "mode": "ratio", "fixedVal": "240", "ratio": "10"},
            {"id": "item_chuan", "name": "穿", "price": "2100", "mode": "ratio", "fixedVal": "315", "ratio": "15"},
            {"id": "item_dao2", "name": "导", "price": "3500", "mode": "ratio", "fixedVal": "350", "ratio": "10"}
          ]
        }
      ]'::jsonb,
      'preset_default',
      false,
      30,
      3
    );
  END IF;
END $$;

-- 5. 内部辅助：鉴权 + 执行定期自动过期清理（未结算记录受保护不自动删）
CREATE OR REPLACE FUNCTION public.rc_auth_check(p_token TEXT)
RETURNS public.rc_users
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user public.rc_users;
  v_purge_days INT;
BEGIN
  IF p_token IS NULL OR length(trim(p_token)) = 0 THEN
    RAISE EXCEPTION '未登录或登录已过期，请重新登录';
  END IF;

  SELECT u.* INTO v_user
  FROM public.rc_sessions s
  JOIN public.rc_users u ON u.id = s.user_id
  WHERE s.token = p_token;

  IF NOT FOUND THEN
    RAISE EXCEPTION '登录状态已失效，请重新登录';
  END IF;

  IF NOT v_user.is_active THEN
    DELETE FROM public.rc_sessions WHERE user_id = v_user.id;
    RAISE EXCEPTION '该账号已被停用，请联系管理员';
  END IF;

  -- 自动清理：仅自动删除「已结算」且超过保留天数的报单，以及超过保留天数的聊天消息
  SELECT auto_purge_days INTO v_purge_days FROM public.rc_config WHERE id = 1;
  IF coalesce(v_purge_days, 0) > 0 THEN
    DELETE FROM public.rc_records
    WHERE is_settled = true
      AND created_at < (now() - make_interval(days => v_purge_days));

    DELETE FROM public.rc_messages
    WHERE created_at < (now() - make_interval(days => v_purge_days));
  END IF;

  RETURN v_user;
END;
$$;

REVOKE ALL ON FUNCTION public.rc_auth_check(TEXT) FROM PUBLIC, anon, authenticated;

-- 内部辅助：获取指定用户生效的项目配置列表
CREATE OR REPLACE FUNCTION public.rc_resolve_user_items(p_user public.rc_users, p_cfg public.rc_config)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_preset JSONB;
BEGIN
  IF p_user.role = 'sub' AND p_user.custom_items IS NOT NULL AND jsonb_typeof(p_user.custom_items) = 'array' AND jsonb_array_length(p_user.custom_items) > 0 THEN
    RETURN p_user.custom_items;
  END IF;

  SELECT elem INTO v_preset
  FROM jsonb_array_elements(p_cfg.presets) AS elem
  WHERE elem->>'id' = p_cfg.active_preset_id
  LIMIT 1;

  IF v_preset IS NULL THEN
    v_preset := p_cfg.presets->0;
  END IF;

  RETURN coalesce(v_preset->'items', '[]'::jsonb);
END;
$$;

REVOKE ALL ON FUNCTION public.rc_resolve_user_items(public.rc_users, public.rc_config) FROM PUBLIC, anon, authenticated;

-- 6. RPC 接口 1：账号登录
CREATE OR REPLACE FUNCTION public.rc_login(p_username TEXT, p_password TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user public.rc_users;
  v_token TEXT;
BEGIN
  SELECT * INTO v_user
  FROM public.rc_users
  WHERE lower(username) = lower(trim(coalesce(p_username, '')));

  IF NOT FOUND THEN
    RAISE EXCEPTION '账号或密码错误';
  END IF;

  IF NOT v_user.is_active THEN
    RAISE EXCEPTION '该账号已被停用，请联系管理员';
  END IF;

  IF v_user.password_hash <> public.rc_hash_pw(v_user.salt, coalesce(p_password, '')) THEN
    RAISE EXCEPTION '账号或密码错误';
  END IF;

  v_token := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
  INSERT INTO public.rc_sessions (token, user_id) VALUES (v_token, v_user.id);

  RETURN jsonb_build_object(
    'token', v_token,
    'user', jsonb_build_object(
      'id', v_user.id,
      'username', v_user.username,
      'displayName', v_user.display_name,
      'role', v_user.role
    )
  );
END;
$$;

-- 7. RPC 接口 2：退出登录 & 修改本人密码
CREATE OR REPLACE FUNCTION public.rc_logout(p_token TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  DELETE FROM public.rc_sessions WHERE token = p_token;
  RETURN jsonb_build_object('ok', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.rc_change_password(
  p_token TEXT,
  p_old_password TEXT,
  p_new_password TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user public.rc_users;
  v_salt TEXT;
BEGIN
  v_user := public.rc_auth_check(p_token);
  IF v_user.password_hash <> public.rc_hash_pw(v_user.salt, coalesce(p_old_password, '')) THEN
    RAISE EXCEPTION '原密码输入错误';
  END IF;
  IF length(coalesce(p_new_password, '')) < 4 THEN
    RAISE EXCEPTION '新密码长度至少 4 位';
  END IF;
  v_salt := gen_random_uuid()::text;
  UPDATE public.rc_users
  SET salt = v_salt,
      password_hash = public.rc_hash_pw(v_salt, p_new_password)
  WHERE id = v_user.id;
  RETURN jsonb_build_object('ok', true);
END;
$$;

-- 8. RPC 接口 3：拉取初始化数据（主账号含导出预警统计；子账号仅下发其专属项目及脱敏单件折算额）
CREATE OR REPLACE FUNCTION public.rc_get_bootstrap(p_token TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user public.rc_users;
  v_cfg public.rc_config;
  v_raw_items JSONB;
  v_masked_items JSONB := '[]'::jsonb;
  v_it JSONB;
  v_price NUMERIC;
  v_ratio NUMERIC;
  v_fixed NUMERIC;
  v_unit NUMERIC;
  v_unexported_cnt BIGINT := 0;
  v_unsettled_cnt BIGINT := 0;
  v_total_cnt BIGINT := 0;
  v_oldest_days INT := 0;
BEGIN
  v_user := public.rc_auth_check(p_token);
  SELECT * INTO v_cfg FROM public.rc_config WHERE id = 1;

  IF v_user.role = 'admin' THEN
    SELECT
      count(*),
      count(*) FILTER (WHERE exported_at IS NULL),
      count(*) FILTER (WHERE is_settled = false),
      coalesce(extract(day FROM (now() - min(created_at)))::int, 0)
    INTO v_total_cnt, v_unexported_cnt, v_unsettled_cnt, v_oldest_days
    FROM public.rc_records;

    RETURN jsonb_build_object(
      'user', jsonb_build_object(
        'id', v_user.id,
        'username', v_user.username,
        'displayName', v_user.display_name,
        'role', v_user.role
      ),
      'activePresetId', v_cfg.active_preset_id,
      'fixed2', v_cfg.fixed2,
      'autoPurgeDays', v_cfg.auto_purge_days,
      'remindDays', v_cfg.remind_days,
      'presets', v_cfg.presets,
      'todayStr', to_char(now() AT TIME ZONE 'Asia/Shanghai', 'YYYY-MM-DD'),
      'retentionStats', jsonb_build_object(
        'totalCount', v_total_cnt,
        'unexportedCount', v_unexported_cnt,
        'unsettledCount', v_unsettled_cnt,
        'oldestDays', v_oldest_days
      )
    );
  END IF;

  -- 子账号：读取其专属独立配置项目，并在服务端算好单件折算值，彻底隐去单价与比例百分比
  v_raw_items := public.rc_resolve_user_items(v_user, v_cfg);

  FOR v_it IN SELECT * FROM jsonb_array_elements(v_raw_items)
  LOOP
    IF coalesce(v_it->>'mode', 'ratio') = 'fixed' THEN
      v_fixed := public.rc_signed_num(v_it->>'fixedVal');
      v_unit := coalesce(v_fixed, 0);
    ELSE
      v_price := public.rc_signed_num(v_it->>'price');
      v_ratio := NULLIF(regexp_replace(coalesce(v_it->>'ratio', '0'), '[^0-9.]', '', 'g'), '')::numeric;
      v_unit := coalesce(v_price, 0) * coalesce(v_ratio, 0) / 100.0;
    END IF;

    v_masked_items := v_masked_items || jsonb_build_array(
      jsonb_build_object(
        'id', v_it->>'id',
        'name', v_it->>'name',
        'unitConvert', trim(trailing '.' from trim(trailing '0' from to_char(v_unit, 'FM999999999990.000000')))
      )
    );
  END LOOP;

  RETURN jsonb_build_object(
    'user', jsonb_build_object(
      'id', v_user.id,
      'username', v_user.username,
      'displayName', v_user.display_name,
      'role', v_user.role
    ),
    'fixed2', v_cfg.fixed2,
    'todayStr', to_char(now() AT TIME ZONE 'Asia/Shanghai', 'YYYY-MM-DD'),
    'presetName', v_user.display_name || '专属方案',
    'items', v_masked_items
  );
END;
$$;

-- 9. RPC 接口 4：主账号保存全局模板与定期清理策略
CREATE OR REPLACE FUNCTION public.rc_save_config(
  p_token TEXT,
  p_presets JSONB,
  p_active_preset_id TEXT,
  p_fixed2 BOOLEAN,
  p_auto_purge_days INT DEFAULT NULL,
  p_remind_days INT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user public.rc_users;
BEGIN
  v_user := public.rc_auth_check(p_token);
  IF v_user.role <> 'admin' THEN
    RAISE EXCEPTION '权限不足：仅主账号可修改全局配置';
  END IF;

  UPDATE public.rc_config
  SET presets = coalesce(p_presets, presets),
      active_preset_id = coalesce(p_active_preset_id, active_preset_id),
      fixed2 = coalesce(p_fixed2, fixed2),
      auto_purge_days = coalesce(p_auto_purge_days, auto_purge_days),
      remind_days = coalesce(p_remind_days, remind_days),
      updated_at = now()
  WHERE id = 1;

  RETURN jsonb_build_object('ok', true);
END;
$$;

-- 10. RPC 接口 5：提交计算报单（支持业务日期 biz_date 与正负冲减数量，服务端补算保密原价）
CREATE OR REPLACE FUNCTION public.rc_submit_record(
  p_token TEXT,
  p_items JSONB,
  p_note TEXT DEFAULT '',
  p_biz_date TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user public.rc_users;
  v_cfg public.rc_config;
  v_user_items JSONB;
  v_scheme_label TEXT;
  v_biz_date TEXT;
  v_cfg_item JSONB;
  v_req_item JSONB;
  v_qty_map JSONB := '{}'::jsonb;
  v_qty NUMERIC;
  v_price NUMERIC;
  v_ratio NUMERIC;
  v_fixed NUMERIC;
  v_raw_sub NUMERIC;
  v_ratio_sub NUMERIC;
  v_total_raw NUMERIC := 0;
  v_total_ratio NUMERIC := 0;
  v_non_zero_cnt INT := 0;
  v_lines JSONB := '[]'::jsonb;
  v_rec_id UUID;
BEGIN
  v_user := public.rc_auth_check(p_token);
  SELECT * INTO v_cfg FROM public.rc_config WHERE id = 1;

  v_user_items := public.rc_resolve_user_items(v_user, v_cfg);
  v_scheme_label := CASE WHEN v_user.role = 'sub' THEN v_user.display_name || '专属参数' ELSE '主账号录单' END;
  v_biz_date := coalesce(NULLIF(trim(coalesce(p_biz_date, '')), ''), to_char(now() AT TIME ZONE 'Asia/Shanghai', 'YYYY-MM-DD'));

  FOR v_req_item IN SELECT * FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb))
  LOOP
    v_qty_map := v_qty_map || jsonb_build_object(v_req_item->>'id', v_req_item->>'qty');
  END LOOP;

  FOR v_cfg_item IN SELECT * FROM jsonb_array_elements(v_user_items)
  LOOP
    v_qty := coalesce(NULLIF(regexp_replace(coalesce(v_qty_map->>(v_cfg_item->>'id'), '0'), '[^0-9.-]', '', 'g'), '')::numeric, 0);
    IF v_qty <> 0 THEN
      v_non_zero_cnt := v_non_zero_cnt + 1;
      v_price := public.rc_signed_num(v_cfg_item->>'price');
      v_raw_sub := v_price * v_qty;

      IF coalesce(v_cfg_item->>'mode', 'ratio') = 'fixed' THEN
        v_fixed := public.rc_signed_num(v_cfg_item->>'fixedVal');
        v_ratio_sub := v_fixed * v_qty;
      ELSE
        v_ratio := coalesce(NULLIF(regexp_replace(coalesce(v_cfg_item->>'ratio', '0'), '[^0-9.]', '', 'g'), '')::numeric, 0);
        v_ratio_sub := v_raw_sub * v_ratio / 100.0;
      END IF;

      v_total_raw := v_total_raw + v_raw_sub;
      v_total_ratio := v_total_ratio + v_ratio_sub;

      v_lines := v_lines || jsonb_build_array(
        jsonb_build_object(
          'id', v_cfg_item->>'id',
          'name', v_cfg_item->>'name',
          'qty', trim(trailing '.' from trim(trailing '0' from to_char(v_qty, 'FM999999999990.000000'))),
          'price', v_cfg_item->>'price',
          'mode', coalesce(v_cfg_item->>'mode', 'ratio'),
          'ratio', coalesce(v_cfg_item->>'ratio', '0'),
          'fixedVal', coalesce(v_cfg_item->>'fixedVal', '0'),
          'rawSub', trim(trailing '.' from trim(trailing '0' from to_char(v_raw_sub, 'FM999999999990.000000'))),
          'ratioSub', trim(trailing '.' from trim(trailing '0' from to_char(v_ratio_sub, 'FM999999999990.000000')))
        )
      );
    END IF;
  END LOOP;

  IF v_non_zero_cnt <= 0 THEN
    RAISE EXCEPTION '请至少填写一项非 0 数量后再提交';
  END IF;

  INSERT INTO public.rc_records (user_id, submitter_name, preset_name, biz_date, note, lines, total_raw, total_ratio)
  VALUES (
    v_user.id,
    v_user.display_name,
    v_scheme_label,
    v_biz_date,
    trim(coalesce(p_note, '')),
    v_lines,
    v_total_raw,
    v_total_ratio
  )
  RETURNING id INTO v_rec_id;

  RETURN jsonb_build_object(
    'ok', true,
    'recordId', v_rec_id,
    'bizDate', v_biz_date,
    'totalRatio', trim(trailing '.' from trim(trailing '0' from to_char(v_total_ratio, 'FM999999999990.000000')))
  );
END;
$$;

-- 11. RPC 接口 6：查询提交记录（子账号仅本人且隐藏原价，含结算状态；主账号查看全员完整数据）
CREATE OR REPLACE FUNCTION public.rc_list_records(
  p_token TEXT,
  p_filter_user_id TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user public.rc_users;
  v_filter_uuid UUID := NULLIF(trim(coalesce(p_filter_user_id, '')), '')::uuid;
  v_result JSONB := '[]'::jsonb;
  v_rec RECORD;
  v_masked_lines JSONB;
  v_line JSONB;
BEGIN
  v_user := public.rc_auth_check(p_token);

  IF v_user.role = 'admin' THEN
    SELECT coalesce(jsonb_agg(
      jsonb_build_object(
        'id', r.id,
        'userId', r.user_id,
        'submitterName', r.submitter_name,
        'presetName', r.preset_name,
        'bizDate', r.biz_date,
        'note', r.note,
        'time', to_char(r.created_at AT TIME ZONE 'Asia/Shanghai', 'YYYY-MM-DD HH24:MI'),
        'createdAt', r.created_at,
        'isSettled', r.is_settled,
        'isExported', (r.exported_at IS NOT NULL),
        'lines', r.lines,
        'totalRaw', trim(trailing '.' from trim(trailing '0' from to_char(r.total_raw, 'FM999999999990.000000'))),
        'totalRatio', trim(trailing '.' from trim(trailing '0' from to_char(r.total_ratio, 'FM999999999990.000000')))
      ) ORDER BY r.biz_date DESC, r.created_at DESC
    ), '[]'::jsonb)
    INTO v_result
    FROM public.rc_records r
    WHERE (v_filter_uuid IS NULL OR r.user_id = v_filter_uuid);

    RETURN v_result;
  END IF;

  FOR v_rec IN
    SELECT * FROM public.rc_records
    WHERE user_id = v_user.id
    ORDER BY biz_date DESC, created_at DESC
    LIMIT 300
  LOOP
    v_masked_lines := '[]'::jsonb;
    FOR v_line IN SELECT * FROM jsonb_array_elements(v_rec.lines)
    LOOP
      v_masked_lines := v_masked_lines || jsonb_build_array(
        jsonb_build_object(
          'name', v_line->>'name',
          'qty', v_line->>'qty',
          'ratioSub', v_line->>'ratioSub'
        )
      );
    END LOOP;

    v_result := v_result || jsonb_build_array(
      jsonb_build_object(
        'id', v_rec.id,
        'submitterName', v_rec.submitter_name,
        'bizDate', v_rec.biz_date,
        'note', v_rec.note,
        'time', to_char(v_rec.created_at AT TIME ZONE 'Asia/Shanghai', 'YYYY-MM-DD HH24:MI'),
        'isSettled', v_rec.is_settled,
        'lines', v_masked_lines,
        'totalRatio', trim(trailing '.' from trim(trailing '0' from to_char(v_rec.total_ratio, 'FM999999999990.000000')))
      )
    );
  END LOOP;

  RETURN v_result;
END;
$$;

-- 12. RPC 接口 7：主账号切换单条/批量结算状态 & 单条删除 & 归档清理
CREATE OR REPLACE FUNCTION public.rc_admin_set_settled(
  p_token TEXT,
  p_record_ids JSONB,
  p_settled BOOLEAN DEFAULT true
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user public.rc_users;
  v_cnt INT;
BEGIN
  v_user := public.rc_auth_check(p_token);
  IF v_user.role <> 'admin' THEN
    RAISE EXCEPTION '权限不足';
  END IF;

  UPDATE public.rc_records
  SET is_settled = coalesce(p_settled, true),
      settled_at = CASE WHEN coalesce(p_settled, true) THEN now() ELSE NULL END
  WHERE id IN (
    SELECT (NULLIF(trim(val), '')::uuid)
    FROM jsonb_array_elements_text(coalesce(p_record_ids, '[]'::jsonb)) AS val
  );

  GET DIAGNOSTICS v_cnt = ROW_COUNT;
  RETURN jsonb_build_object('ok', true, 'updatedCount', v_cnt);
END;
$$;

CREATE OR REPLACE FUNCTION public.rc_delete_record(p_token TEXT, p_record_id TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user public.rc_users;
  v_rec_uuid UUID := NULLIF(trim(coalesce(p_record_id, '')), '')::uuid;
BEGIN
  v_user := public.rc_auth_check(p_token);
  IF v_user.role <> 'admin' THEN
    RAISE EXCEPTION '权限不足：子账号提交后不可删除记录';
  END IF;

  DELETE FROM public.rc_records WHERE id = v_rec_uuid;
  RETURN jsonb_build_object('ok', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.rc_admin_mark_exported(p_token TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user public.rc_users;
  v_cnt INT;
BEGIN
  v_user := public.rc_auth_check(p_token);
  IF v_user.role <> 'admin' THEN
    RAISE EXCEPTION '权限不足';
  END IF;

  UPDATE public.rc_records SET exported_at = now() WHERE exported_at IS NULL;
  GET DIAGNOSTICS v_cnt = ROW_COUNT;
  RETURN jsonb_build_object('ok', true, 'markedCount', v_cnt);
END;
$$;

CREATE OR REPLACE FUNCTION public.rc_admin_purge_records(
  p_token TEXT,
  p_mode TEXT, -- 'settled' | 'exported' | 'older_than' | 'all'
  p_before_days INT DEFAULT 7
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user public.rc_users;
  v_deleted INT := 0;
BEGIN
  v_user := public.rc_auth_check(p_token);
  IF v_user.role <> 'admin' THEN
    RAISE EXCEPTION '权限不足';
  END IF;

  IF p_mode = 'settled' THEN
    DELETE FROM public.rc_records WHERE is_settled = true;
  ELSIF p_mode = 'exported' THEN
    DELETE FROM public.rc_records WHERE exported_at IS NOT NULL;
  ELSIF p_mode = 'older_than' THEN
    DELETE FROM public.rc_records
    WHERE is_settled = true
      AND created_at < (now() - make_interval(days => greatest(coalesce(p_before_days, 7), 1)));
  ELSIF p_mode = 'all' THEN
    DELETE FROM public.rc_records WHERE true;
  ELSE
    RAISE EXCEPTION '未知的清理模式';
  END IF;

  GET DIAGNOSTICS v_deleted = ROW_COUNT;
  RETURN jsonb_build_object('ok', true, 'deletedCount', v_deleted);
END;
$$;

-- 13. RPC 接口 8：管理员子账号管理（含一人一策 customItems）
CREATE OR REPLACE FUNCTION public.rc_admin_list_users(p_token TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user public.rc_users;
  v_cfg public.rc_config;
  v_res JSONB;
BEGIN
  v_user := public.rc_auth_check(p_token);
  IF v_user.role <> 'admin' THEN
    RAISE EXCEPTION '权限不足';
  END IF;

  SELECT * INTO v_cfg FROM public.rc_config WHERE id = 1;

  SELECT coalesce(jsonb_agg(
    jsonb_build_object(
      'id', u.id,
      'username', u.username,
      'displayName', u.display_name,
      'role', u.role,
      'isActive', u.is_active,
      'customItems', public.rc_resolve_user_items(u, v_cfg),
      'recordCount', coalesce(st.cnt, 0),
      'unsettledCount', coalesce(st.unsettled_cnt, 0),
      'sumRaw', trim(trailing '.' from trim(trailing '0' from to_char(coalesce(st.sum_raw, 0), 'FM999999999990.000000'))),
      'sumRatio', trim(trailing '.' from trim(trailing '0' from to_char(coalesce(st.sum_ratio, 0), 'FM999999999990.000000')))
    ) ORDER BY (CASE WHEN u.role = 'admin' THEN 0 ELSE 1 END), u.created_at ASC
  ), '[]'::jsonb)
  INTO v_res
  FROM public.rc_users u
  LEFT JOIN (
    SELECT
      user_id,
      count(*) AS cnt,
      count(*) FILTER (WHERE is_settled = false) AS unsettled_cnt,
      sum(total_raw) AS sum_raw,
      sum(total_ratio) AS sum_ratio
    FROM public.rc_records
    GROUP BY user_id
  ) st ON st.user_id = u.id;

  RETURN v_res;
END;
$$;

CREATE OR REPLACE FUNCTION public.rc_admin_save_user(
  p_token TEXT,
  p_user_id TEXT DEFAULT NULL,
  p_username TEXT DEFAULT '',
  p_display_name TEXT DEFAULT '',
  p_password TEXT DEFAULT '',
  p_is_active BOOLEAN DEFAULT true,
  p_custom_items JSONB DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_admin public.rc_users;
  v_cfg public.rc_config;
  v_uid UUID := NULLIF(trim(coalesce(p_user_id, '')), '')::uuid;
  v_uname TEXT := trim(coalesce(p_username, ''));
  v_dname TEXT := trim(coalesce(p_display_name, ''));
  v_salt TEXT;
  v_init_items JSONB;
BEGIN
  v_admin := public.rc_auth_check(p_token);
  IF v_admin.role <> 'admin' THEN
    RAISE EXCEPTION '权限不足';
  END IF;

  IF length(v_uname) = 0 THEN
    RAISE EXCEPTION '登录账号不能为空';
  END IF;
  IF length(v_dname) = 0 THEN
    v_dname := v_uname;
  END IF;

  SELECT * INTO v_cfg FROM public.rc_config WHERE id = 1;

  IF v_uid IS NULL THEN
    IF length(coalesce(p_password, '')) < 4 THEN
      RAISE EXCEPTION '密码长度请至少设置 4 位';
    END IF;
    IF EXISTS (SELECT 1 FROM public.rc_users WHERE lower(username) = lower(v_uname)) THEN
      RAISE EXCEPTION '该登录账号已存在，请换一个名称';
    END IF;
    v_salt := gen_random_uuid()::text;
    v_init_items := coalesce(p_custom_items, (v_cfg.presets->0->'items'));
    INSERT INTO public.rc_users (username, display_name, role, salt, password_hash, is_active, custom_items)
    VALUES (v_uname, v_dname, 'sub', v_salt, public.rc_hash_pw(v_salt, p_password), coalesce(p_is_active, true), v_init_items);
  ELSE
    IF EXISTS (SELECT 1 FROM public.rc_users WHERE lower(username) = lower(v_uname) AND id <> v_uid) THEN
      RAISE EXCEPTION '该登录账号已被占用';
    END IF;

    UPDATE public.rc_users
    SET username = v_uname,
        display_name = v_dname,
        is_active = CASE WHEN id = v_admin.id THEN true ELSE coalesce(p_is_active, true) END,
        custom_items = COALESCE(p_custom_items, custom_items)
    WHERE id = v_uid;

    IF length(coalesce(p_password, '')) > 0 THEN
      IF length(p_password) < 4 THEN
        RAISE EXCEPTION '新密码长度请至少设置 4 位';
      END IF;
      v_salt := gen_random_uuid()::text;
      UPDATE public.rc_users
      SET salt = v_salt,
          password_hash = public.rc_hash_pw(v_salt, p_password)
      WHERE id = v_uid;
    END IF;

    IF NOT coalesce(p_is_active, true) AND v_uid <> v_admin.id THEN
      DELETE FROM public.rc_sessions WHERE user_id = v_uid;
    END IF;
  END IF;

  RETURN jsonb_build_object('ok', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.rc_admin_delete_user(p_token TEXT, p_target_user_id TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_admin public.rc_users;
  v_target public.rc_users;
  v_target_uuid UUID := NULLIF(trim(coalesce(p_target_user_id, '')), '')::uuid;
BEGIN
  v_admin := public.rc_auth_check(p_token);
  IF v_admin.role <> 'admin' THEN
    RAISE EXCEPTION '权限不足';
  END IF;

  SELECT * INTO v_target FROM public.rc_users WHERE id = v_target_uuid;
  IF NOT FOUND THEN
    RAISE EXCEPTION '账号不存在';
  END IF;
  IF v_target.role = 'admin' THEN
    RAISE EXCEPTION '不能删除主管理员账号';
  END IF;

  DELETE FROM public.rc_users WHERE id = v_target_uuid;
  RETURN jsonb_build_object('ok', true);
END;
$$;

-- ============================================================================
-- 14. RPC 接口 9～12：群聊与一对一私聊（支持文字 + 压缩高清图片 + 未读角标 + 清理）
-- ============================================================================

-- 聊天会话总览（全员工作群 + 所有活跃队友一对一私聊入口 + 未读消息数）
CREATE OR REPLACE FUNCTION public.rc_chat_overview(p_token TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me public.rc_users;
  v_group_read TIMESTAMPTZ;
  v_group_unread INT := 0;
  v_group_last RECORD;
  v_has_group_last BOOLEAN := false;
  v_peers JSONB := '[]'::jsonb;
  v_peer RECORD;
  v_dm_read TIMESTAMPTZ;
  v_dm_unread INT;
  v_dm_last RECORD;
  v_has_dm_last BOOLEAN;
  v_total_unread INT := 0;
BEGIN
  v_me := public.rc_auth_check(p_token);

  -- 1. 全员工作群统计
  SELECT last_read_at INTO v_group_read
  FROM public.rc_chat_reads
  WHERE user_id = v_me.id AND peer_key = 'group';

  SELECT count(*)::int INTO v_group_unread
  FROM public.rc_messages
  WHERE room_type = 'group'
    AND sender_id <> v_me.id
    AND created_at > coalesce(v_group_read, '1970-01-01'::timestamptz);

  SELECT sender_name, msg_type, content, to_char(created_at AT TIME ZONE 'Asia/Shanghai', 'MM-DD HH24:MI') AS t_str
  INTO v_group_last
  FROM public.rc_messages
  WHERE room_type = 'group'
  ORDER BY created_at DESC
  LIMIT 1;
  v_has_group_last := FOUND;

  v_total_unread := v_total_unread + v_group_unread;

  -- 2. 各成员一对一私聊统计
  FOR v_peer IN
    SELECT id, display_name, role
    FROM public.rc_users
    WHERE is_active = true AND id <> v_me.id
    ORDER BY (CASE WHEN role = 'admin' THEN 0 ELSE 1 END), created_at ASC
  LOOP
    SELECT last_read_at INTO v_dm_read
    FROM public.rc_chat_reads
    WHERE user_id = v_me.id AND peer_key = v_peer.id::text;

    SELECT count(*)::int INTO v_dm_unread
    FROM public.rc_messages
    WHERE room_type = 'dm'
      AND sender_id = v_peer.id
      AND receiver_id = v_me.id
      AND created_at > coalesce(v_dm_read, '1970-01-01'::timestamptz);

    SELECT sender_id, msg_type, content, to_char(created_at AT TIME ZONE 'Asia/Shanghai', 'MM-DD HH24:MI') AS t_str, created_at
    INTO v_dm_last
    FROM public.rc_messages
    WHERE room_type = 'dm'
      AND ((sender_id = v_me.id AND receiver_id = v_peer.id) OR (sender_id = v_peer.id AND receiver_id = v_me.id))
    ORDER BY created_at DESC
    LIMIT 1;
    v_has_dm_last := FOUND;

    v_total_unread := v_total_unread + v_dm_unread;

    v_peers := v_peers || jsonb_build_array(
      jsonb_build_object(
        'peerKey', v_peer.id::text,
        'displayName', v_peer.display_name,
        'role', v_peer.role,
        'unread', v_dm_unread,
        'lastTime', CASE WHEN v_has_dm_last THEN v_dm_last.t_str ELSE '' END,
        'lastPreview', CASE
          WHEN NOT v_has_dm_last THEN '点击发起一对一私聊'
          WHEN v_dm_last.msg_type = 'image' THEN '[图片]'
          ELSE left(v_dm_last.content, 28)
        END
      )
    );
  END LOOP;

  RETURN jsonb_build_object(
    'totalUnread', v_total_unread,
    'group', jsonb_build_object(
      'peerKey', 'group',
      'displayName', '全员工作群',
      'unread', v_group_unread,
      'lastTime', CASE WHEN v_has_group_last THEN v_group_last.t_str ELSE '' END,
      'lastPreview', CASE
        WHEN NOT v_has_group_last THEN '群内可发送图片与消息'
        WHEN v_group_last.msg_type = 'image' THEN v_group_last.sender_name || ': [图片]'
        ELSE v_group_last.sender_name || ': ' || left(v_group_last.content, 24)
      END
    ),
    'peers', v_peers
  );
END;
$$;

-- 拉取指定会话历史消息并标记为已读（私聊严格校验仅收发双方可见）
CREATE OR REPLACE FUNCTION public.rc_chat_history(
  p_token TEXT,
  p_peer_key TEXT,
  p_limit INT DEFAULT 60
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me public.rc_users;
  v_peer_uuid UUID;
  v_msgs JSONB;
BEGIN
  v_me := public.rc_auth_check(p_token);

  INSERT INTO public.rc_chat_reads (user_id, peer_key, last_read_at)
  VALUES (v_me.id, p_peer_key, now())
  ON CONFLICT (user_id, peer_key) DO UPDATE SET last_read_at = now();

  IF p_peer_key = 'group' THEN
    SELECT coalesce(jsonb_agg(sub.obj ORDER BY sub.created_at ASC), '[]'::jsonb)
    INTO v_msgs
    FROM (
      SELECT
        m.created_at,
        jsonb_build_object(
          'id', m.id,
          'senderId', m.sender_id,
          'senderName', m.sender_name,
          'isMine', (m.sender_id = v_me.id),
          'msgType', m.msg_type,
          'content', m.content,
          'time', to_char(m.created_at AT TIME ZONE 'Asia/Shanghai', 'MM-DD HH24:MI')
        ) AS obj
      FROM public.rc_messages m
      WHERE m.room_type = 'group'
      ORDER BY m.created_at DESC
      LIMIT greatest(least(coalesce(p_limit, 60), 150), 10)
    ) sub;

    RETURN v_msgs;
  END IF;

  v_peer_uuid := NULLIF(trim(coalesce(p_peer_key, '')), '')::uuid;
  IF v_peer_uuid IS NULL THEN
    RAISE EXCEPTION '无效的会话目标';
  END IF;

  SELECT coalesce(jsonb_agg(sub.obj ORDER BY sub.created_at ASC), '[]'::jsonb)
  INTO v_msgs
  FROM (
    SELECT
      m.created_at,
      jsonb_build_object(
        'id', m.id,
        'senderId', m.sender_id,
        'senderName', m.sender_name,
        'isMine', (m.sender_id = v_me.id),
        'msgType', m.msg_type,
        'content', m.content,
        'time', to_char(m.created_at AT TIME ZONE 'Asia/Shanghai', 'MM-DD HH24:MI')
      ) AS obj
    FROM public.rc_messages m
    WHERE m.room_type = 'dm'
      AND ((m.sender_id = v_me.id AND m.receiver_id = v_peer_uuid)
        OR (m.sender_id = v_peer_uuid AND m.receiver_id = v_me.id))
    ORDER BY m.created_at DESC
    LIMIT greatest(least(coalesce(p_limit, 60), 150), 10)
  ) sub;

  RETURN v_msgs;
END;
$$;

-- 发送文字或图片消息
CREATE OR REPLACE FUNCTION public.rc_chat_send(
  p_token TEXT,
  p_peer_key TEXT,
  p_msg_type TEXT,
  p_content TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me public.rc_users;
  v_peer_uuid UUID;
  v_type TEXT := CASE WHEN p_msg_type = 'image' THEN 'image' ELSE 'text' END;
  v_body TEXT := trim(coalesce(p_content, ''));
  v_msg_id UUID;
BEGIN
  v_me := public.rc_auth_check(p_token);

  IF length(v_body) = 0 THEN
    RAISE EXCEPTION '发送内容不能为空';
  END IF;

  IF length(v_body) > 2200000 THEN
    RAISE EXCEPTION '图片体积过大，请重试';
  END IF;

  IF p_peer_key = 'group' THEN
    INSERT INTO public.rc_messages (room_type, sender_id, sender_name, receiver_id, msg_type, content)
    VALUES ('group', v_me.id, v_me.display_name, NULL, v_type, v_body)
    RETURNING id INTO v_msg_id;
  ELSE
    v_peer_uuid := NULLIF(trim(coalesce(p_peer_key, '')), '')::uuid;
    IF v_peer_uuid IS NULL OR NOT EXISTS (SELECT 1 FROM public.rc_users WHERE id = v_peer_uuid AND is_active = true) THEN
      RAISE EXCEPTION '接收方账号不存在或已停用';
    END IF;
    INSERT INTO public.rc_messages (room_type, sender_id, sender_name, receiver_id, msg_type, content)
    VALUES ('dm', v_me.id, v_me.display_name, v_peer_uuid, v_type, v_body)
    RETURNING id INTO v_msg_id;
  END IF;

  INSERT INTO public.rc_chat_reads (user_id, peer_key, last_read_at)
  VALUES (v_me.id, p_peer_key, now())
  ON CONFLICT (user_id, peer_key) DO UPDATE SET last_read_at = now();

  RETURN jsonb_build_object('ok', true, 'id', v_msg_id);
END;
$$;

-- 主账号清理云端聊天消息与图片
CREATE OR REPLACE FUNCTION public.rc_admin_purge_chat(
  p_token TEXT,
  p_mode TEXT DEFAULT 'all', -- 'older_than' | 'all'
  p_before_days INT DEFAULT 30
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user public.rc_users;
  v_deleted INT := 0;
BEGIN
  v_user := public.rc_auth_check(p_token);
  IF v_user.role <> 'admin' THEN
    RAISE EXCEPTION '权限不足：仅管理员可批量清理聊天记录';
  END IF;

  IF p_mode = 'older_than' THEN
    DELETE FROM public.rc_messages
    WHERE created_at < (now() - make_interval(days => greatest(coalesce(p_before_days, 7), 1)));
  ELSE
    DELETE FROM public.rc_messages WHERE true;
  END IF;

  GET DIAGNOSTICS v_deleted = ROW_COUNT;
  RETURN jsonb_build_object('ok', true, 'deletedCount', v_deleted);
END;
$$;

-- 15. 开放受控 RPC 接口给前端调用并立即刷新 API 缓存
GRANT USAGE ON SCHEMA public TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_login(TEXT, TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_logout(TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_change_password(TEXT, TEXT, TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_get_bootstrap(TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_save_config(TEXT, JSONB, TEXT, BOOLEAN, INT, INT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_submit_record(TEXT, JSONB, TEXT, TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_list_records(TEXT, TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_admin_set_settled(TEXT, JSONB, BOOLEAN) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_delete_record(TEXT, TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_admin_mark_exported(TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_admin_purge_records(TEXT, TEXT, INT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_admin_list_users(TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_admin_save_user(TEXT, TEXT, TEXT, TEXT, TEXT, BOOLEAN, JSONB) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_admin_delete_user(TEXT, TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_chat_overview(TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_chat_history(TEXT, TEXT, INT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_chat_send(TEXT, TEXT, TEXT, TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rc_admin_purge_chat(TEXT, TEXT, INT) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
