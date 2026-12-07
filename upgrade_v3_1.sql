-- ============================================================================
-- 耗材比例计算器 v3.1 增量升级脚本：管理员永久删除单张/多张聊天照片或消息
-- 使用方法：打开 Supabase 控制台左侧 SQL Editor -> 新建查询 -> 粘贴运行即可
-- ============================================================================

CREATE OR REPLACE FUNCTION public.rc_admin_delete_messages(
  p_token TEXT,
  p_message_ids JSONB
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
    RAISE EXCEPTION '权限不足：仅管理员可删除聊天消息或图片';
  END IF;

  DELETE FROM public.rc_messages
  WHERE id IN (
    SELECT (NULLIF(trim(val), '')::uuid)
    FROM jsonb_array_elements_text(coalesce(p_message_ids, '[]'::jsonb)) AS val
  );

  GET DIAGNOSTICS v_deleted = ROW_COUNT;
  RETURN jsonb_build_object('ok', true, 'deletedCount', v_deleted);
END;
$$;

GRANT EXECUTE ON FUNCTION public.rc_admin_delete_messages(TEXT, JSONB) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
