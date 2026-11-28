CREATE OR REPLACE FUNCTION public.customer_reservation_summary(p_booking uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path TO '' AS $$
 SELECT jsonb_build_object(
 'city',a.city,'starts_at',a.starts_at,'ends_at',a.ends_at,'selection',a.selection,'total_ars',a.total_ars,'deposit_ars',a.deposit_ars,
 'status',CASE WHEN a.status='held' AND a.expires_at<=now() THEN 'expired' ELSE a.status END,
 'cancelled_at',(SELECT max(h.created_at) FROM public.reservation_admin_history h WHERE h.appointment_id=a.id AND h.action='cancel'),
 'rescheduled_at',(SELECT max(h.created_at) FROM public.reservation_admin_history h WHERE h.appointment_id=a.id AND h.action='reschedule'),
 'payment_state',CASE WHEN a.source='manual' OR a.deposit_ars=0 THEN 'not_required'
 WHEN i.kind IN ('charged_back','in_mediation') THEN 'review'
 WHEN i.kind='refunded' AND i.refunded_ars=i.amount_ars AND i.amount_ars>0 THEN 'refunded'
 WHEN i.kind='partial_refund' AND i.refunded_ars>0 THEN 'partial'
 WHEN a.status='payment_review' THEN 'review'
 WHEN a.payment_id IS NOT NULL AND a.status='cancelled' THEN 'refund_unverified'
 WHEN a.payment_id IS NOT NULL THEN 'paid'
 WHEN a.status IN ('cancelled','expired') THEN 'unverified'
 ELSE 'pending' END,
 'refunded_ars',CASE WHEN i.kind IN ('refunded','partial_refund') THEN i.refunded_ars ELSE NULL END)
 FROM public.appointments a LEFT JOIN LATERAL (SELECT kind,amount_ars,refunded_ars FROM public.deposit_incidents d WHERE d.appointment_id=a.id AND d.payment_id=a.payment_id AND d.kind IN ('refunded','partial_refund','charged_back','in_mediation') ORDER BY provider_updated_at DESC,recorded_at DESC LIMIT 1) i ON true
 WHERE a.id=p_booking
$$;
REVOKE EXECUTE ON FUNCTION public.customer_reservation_summary(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.customer_reservation_summary(uuid) TO service_role;
CREATE OR REPLACE FUNCTION public.customer_reservation_list(p_user uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path TO '' AS $$
 SELECT coalesce(jsonb_agg(public.customer_reservation_summary(t.id) ORDER BY t.starts_at DESC),'[]'::jsonb)
 FROM (SELECT id,starts_at FROM public.appointments WHERE customer_user_id=p_user ORDER BY starts_at DESC LIMIT 100) t
$$;
REVOKE EXECUTE ON FUNCTION public.customer_reservation_list(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.customer_reservation_list(uuid) TO service_role;
CREATE OR REPLACE FUNCTION public.lookup_guest_status(p_phone text, p_key text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE window_start timestamptz=date_trunc('minute',now()); n integer; global_n integer; result jsonb;
BEGIN
 IF p_phone IS NULL OR p_phone !~ '^[0-9]{10}$' OR p_key IS NULL OR p_key !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'invalid_input'; END IF;
 PERFORM pg_catalog.pg_advisory_xact_lock(75218433::bigint);
 DELETE FROM public.guest_lookup_limits WHERE bucket<now()-interval '1 hour';
 INSERT INTO public.guest_lookup_limits(lookup_key,bucket) VALUES('global',window_start) ON CONFLICT(lookup_key,bucket) DO UPDATE SET attempts=public.guest_lookup_limits.attempts+1 RETURNING attempts INTO global_n;
 IF global_n>60 THEN RETURN jsonb_build_object('limited',true); END IF;
 INSERT INTO public.guest_lookup_limits(lookup_key,bucket) VALUES(p_key,window_start) ON CONFLICT(lookup_key,bucket) DO UPDATE SET attempts=public.guest_lookup_limits.attempts+1 RETURNING attempts INTO n;
 IF n>5 THEN RETURN jsonb_build_object('limited',true); END IF;
 SELECT coalesce(jsonb_agg(DISTINCT jsonb_build_object('status',s->>'status','payment_state',s->>'payment_state')),'[]'::jsonb) INTO result FROM public.appointments a
 CROSS JOIN LATERAL (SELECT public.customer_reservation_summary(a.id) AS s) summary
 WHERE (a.starts_at>now() OR a.starts_at>=now()-interval '30 days' OR EXISTS(SELECT 1 FROM public.reservation_admin_history h WHERE h.appointment_id=a.id AND h.action='cancel' AND h.created_at>=now()-interval '30 days'))
 AND regexp_replace(a.customer_phone,'[^0-9]','','g') IN (p_phone,'549'||p_phone,'54'||p_phone,'0'||p_phone);
 RETURN jsonb_build_object('results',result,'statuses',(SELECT coalesce(jsonb_agg(DISTINCT x->>'status'),'[]'::jsonb) FROM jsonb_array_elements(result) x));
END $function$;
REVOKE EXECUTE ON FUNCTION public.lookup_guest_status(text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.lookup_guest_status(text,text) TO service_role;