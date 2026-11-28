CREATE TABLE IF NOT EXISTS public.reservation_admin_history (
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, appointment_id uuid NOT NULL REFERENCES public.appointments(id), actor_id uuid NOT NULL, action text NOT NULL CHECK(action IN ('cancel','reschedule')), reason text NOT NULL, old_status text NOT NULL, old_city smallint NOT NULL, old_start timestamptz NOT NULL, new_city smallint, new_start timestamptz, created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.reservation_admin_history ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.reservation_admin_history FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.reservation_admin_history TO authenticated;
GRANT ALL ON public.reservation_admin_history TO service_role;
CREATE POLICY admin_read_reservation_history ON public.reservation_admin_history FOR SELECT TO authenticated USING ((select auth.jwt()->'app_metadata'->>'lucy_role')='admin');
CREATE OR REPLACE FUNCTION public.manage_reservation(p_booking uuid,p_actor uuid,p_action text,p_reason text,p_expected_start timestamptz,p_expected_status text,p_city integer,p_date date,p_time time)
RETURNS jsonb LANGUAGE plpgsql SET search_path TO '' AS $$
DECLARE a public.appointments%rowtype; cfg jsonb; start_new timestamptz; end_new timestamptz;
BEGIN
 IF p_actor IS NULL OR NOT EXISTS(SELECT 1 FROM auth.users u WHERE u.id=p_actor AND u.email_confirmed_at IS NOT NULL AND u.raw_app_meta_data->>'lucy_role'='admin') THEN RAISE EXCEPTION 'forbidden'; END IF;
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
END $$;
REVOKE EXECUTE ON FUNCTION public.manage_reservation(uuid,uuid,text,text,timestamptz,text,integer,date,time) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.manage_reservation(uuid,uuid,text,text,timestamptz,text,integer,date,time) TO service_role;
CREATE OR REPLACE FUNCTION public.refund_payment_context(p_booking uuid,p_seller text,p_payment text)
RETURNS jsonb LANGUAGE sql STABLE SET search_path TO '' AS $$
 SELECT jsonb_build_object('eligible',true,'amount',p.amount_ars,'status',a.status)
 FROM public.appointments a JOIN public.deposit_checkouts c ON c.appointment_id=a.id
 JOIN public.deposit_payments p ON p.appointment_id=a.id AND p.seller_id=c.seller_id
 WHERE a.id=p_booking AND c.seller_id=p_seller AND p.payment_id=p_payment AND p.currency='ARS' AND p.amount_ars>0
 UNION ALL
 SELECT jsonb_build_object('eligible',true,'amount',i.amount_ars,'status',a.status)
 FROM public.appointments a JOIN public.deposit_checkouts c ON c.appointment_id=a.id
 JOIN public.deposit_incidents i ON i.appointment_id=a.id AND i.seller_id=c.seller_id
 WHERE a.id=p_booking AND c.seller_id=p_seller AND i.payment_id=p_payment AND i.amount_ars>0 AND i.kind IN ('partial_refund','refunded','late_or_unavailable','duplicate_deposit','amount_mismatch') AND NOT EXISTS(SELECT 1 FROM public.deposit_payments p WHERE p.payment_id=p_payment)
 LIMIT 1
$$;
REVOKE EXECUTE ON FUNCTION public.refund_payment_context(uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.refund_payment_context(uuid,text,text) TO service_role;