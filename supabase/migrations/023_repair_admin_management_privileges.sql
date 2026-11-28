CREATE OR REPLACE FUNCTION public.manage_reservation(p_booking uuid, p_actor uuid, p_action text, p_reason text, p_expected_start timestamp with time zone, p_expected_status text, p_city integer, p_date date, p_time time without time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE a public.appointments%rowtype; cfg jsonb; start_new timestamptz; end_new timestamptz;
BEGIN
 -- Actor is authenticated by the Edge Function; only service_role can invoke this RPC.
 IF p_actor IS NULL THEN RAISE EXCEPTION 'forbidden'; END IF;
 IF p_action NOT IN ('cancel','reschedule') OR p_action IS NULL OR length(trim(coalesce(p_reason,''))) NOT BETWEEN 1 AND 300 THEN RAISE EXCEPTION 'invalid_action'; END IF;
 -- Lock configuration before appointment, matching booking hold lock order.
 SELECT payload INTO cfg FROM public.shop_config WHERE id=1 FOR UPDATE;
 SELECT * INTO a FROM public.appointments WHERE id=p_booking FOR UPDATE;
 IF NOT FOUND OR a.starts_at IS DISTINCT FROM p_expected_start OR a.status IS DISTINCT FROM p_expected_status OR a.attendance IS NOT NULL THEN RAISE EXCEPTION 'reservation_changed'; END IF;
 IF p_action='cancel' THEN
  IF a.status NOT IN ('held','confirmed','payment_review') THEN RAISE EXCEPTION 'invalid_status'; END IF;
  UPDATE public.appointments SET status='cancelled' WHERE id=a.id;
 ELSE
  IF a.status<>'confirmed' OR p_city IS NULL OR p_city NOT IN (0,1) OR p_date IS NULL OR p_time IS NULL OR extract(second FROM p_time)<>0 THEN RAISE EXCEPTION 'invalid_slot'; END IF;
  start_new=(p_date+p_time) AT TIME ZONE 'America/Argentina/Cordoba';
  end_new=start_new+(a.ends_at-a.starts_at);
  IF start_new<=now() OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(cfg->'slots') s WHERE (s->>'z')::int=p_city AND s->>'date'=p_date::text AND s->>'time'=to_char(p_time,'HH24:MI') AND NOT coalesce((s->>'busy')::boolean,false))
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(cfg->'blockedDays') b WHERE (b->>'z')::int=p_city AND b->>'date'=p_date::text)
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(cfg->'slots') s WHERE coalesce((s->>'busy')::boolean,false) AND ((s->>'date')::date+(s->>'time')::time) AT TIME ZONE 'America/Argentina/Cordoba' >=start_new AND ((s->>'date')::date+(s->>'time')::time) AT TIME ZONE 'America/Argentina/Cordoba' <end_new) THEN RAISE EXCEPTION 'slot_unavailable'; END IF;
  UPDATE public.appointments SET city=p_city,starts_at=start_new,ends_at=end_new WHERE id=a.id;
 END IF;
 INSERT INTO public.reservation_admin_history(appointment_id,actor_id,action,reason,old_status,old_city,old_start,new_city,new_start) VALUES(a.id,p_actor,p_action,trim(p_reason),a.status,a.city,a.starts_at,CASE WHEN p_action='reschedule' THEN p_city ELSE NULL END,start_new);
 RETURN jsonb_build_object('ok',true,'status',CASE WHEN p_action='cancel' THEN 'cancelled' ELSE a.status END);
END $function$
;
GRANT UPDATE (id) ON public.shop_config TO service_role;
GRANT USAGE ON SEQUENCE public.reservation_admin_history_id_seq TO service_role;
REVOKE EXECUTE ON FUNCTION public.manage_reservation(uuid,uuid,text,text,timestamptz,text,integer,date,time) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.manage_reservation(uuid,uuid,text,text,timestamptz,text,integer,date,time) TO service_role;