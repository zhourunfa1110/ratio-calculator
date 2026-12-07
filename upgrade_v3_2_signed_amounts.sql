-- ============================================================================
-- 计算 v3.1 增量升级：单价和固定值为负数时，提交报单仍按负数结算
-- 使用方法：打开 Supabase / MemFire 控制台左侧 SQL Editor -> 新建查询 -> 粘贴运行
-- 只替换计算函数，不改账号、模板和已有报单
-- ============================================================================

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

NOTIFY pgrst, 'reload schema';
