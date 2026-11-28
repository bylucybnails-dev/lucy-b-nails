const origin='https://lucy-b-nails.by-lucyb-nails.workers.dev';
const headers={'Content-Type':'application/json','Cache-Control':'no-store','Access-Control-Allow-Origin':origin,'Access-Control-Allow-Headers':'authorization,apikey,content-type','Access-Control-Allow-Methods':'POST,OPTIONS','Vary':'Origin'};
const json=(data:unknown,status=200)=>new Response(JSON.stringify(data),{status,headers});
const uuid=(v:unknown)=>typeof v==='string'&&/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(v);
Deno.serve(async(req:Request)=>{
 if(req.headers.get('Origin')!==origin)return json({error:'forbidden'},403);
 if(req.method==='OPTIONS')return new Response(null,{status:204,headers});
 if(req.method!=='POST')return json({error:'method_not_allowed'},405);
 try{
 const base=Deno.env.get('SUPABASE_URL'),key=Deno.env.get('SUPABASE_SERVICE_ROLE_KEY'),auth=req.headers.get('Authorization');
 if(!base||!key||!auth?.startsWith('Bearer '))return json({error:'unauthorized'},401);
 const u=await fetch(base+'/auth/v1/user',{headers:{apikey:key,Authorization:auth},signal:AbortSignal.timeout(8000)});
 if(!u.ok)return json({error:'unauthorized'},401);
 const user=await u.json();if(!uuid(user.id)||!user.email_confirmed_at||user.is_anonymous||user.app_metadata?.lucy_role!=='admin')return json({error:'forbidden'},403);
 const reader=req.body?.getReader();if(!reader)return json({error:'invalid_input'},400);
 const chunks:Uint8Array[]=[];let n=0;while(true){const {done,value}=await reader.read();if(done)break;n+=value.byteLength;if(n>4096){await reader.cancel();return json({error:'body_too_large'},413)}chunks.push(value)}
 const bytes=new Uint8Array(n);let off=0;for(const c of chunks){bytes.set(c,off);off+=c.byteLength}
 const b=JSON.parse(new TextDecoder('utf-8',{fatal:true}).decode(bytes));
 if(!uuid(b.booking_id)||!['cancel','reschedule'].includes(b.action)||typeof b.reason!=='string'||b.reason.trim().length<1||b.reason.length>300||typeof b.expected_start!=='string'||!Number.isFinite(Date.parse(b.expected_start))||!['held','confirmed','payment_review'].includes(b.expected_status))return json({error:'invalid_input'},400);
 if(b.action==='reschedule'&&(![0,1].includes(b.city)||typeof b.date!=='string'||!/^\d{4}-\d{2}-\d{2}$/.test(b.date)||typeof b.time!=='string'||!/^(?:[01]\d|2[0-3]):[0-5]\d$/.test(b.time)))return json({error:'invalid_slot'},400);
 const r=await fetch(base+'/rest/v1/rpc/manage_reservation',{method:'POST',headers:{apikey:key,Authorization:'Bearer '+key,'Content-Type':'application/json'},body:JSON.stringify({p_booking:b.booking_id,p_actor:user.id,p_action:b.action,p_reason:b.reason,p_expected_start:b.expected_start,p_expected_status:b.expected_status,p_city:b.action==='reschedule'?b.city:null,p_date:b.action==='reschedule'?b.date:null,p_time:b.action==='reschedule'?b.time:null}),signal:AbortSignal.timeout(10000)});
 if(!r.ok)return json({error:'reservation_changed_or_unavailable'},409);
 return json(await r.json());
 }catch{return json({error:'operation_failed'},503)}
});