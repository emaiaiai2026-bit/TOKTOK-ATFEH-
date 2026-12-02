import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";

const supabase = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
);

webpush.setVapidDetails(
  Deno.env.get("VAPID_SUBJECT")!,
  Deno.env.get("VAPID_PUBLIC_KEY")!,
  Deno.env.get("VAPID_PRIVATE_KEY")!,
);

Deno.serve(async (req) => {
  if (req.headers.get("x-webhook-secret") !== Deno.env.get("WEBHOOK_SECRET")) {
    return new Response("unauthorized", { status: 401 });
  }
  const { ride } = await req.json();
  if (!ride || !ride.customer_id) return new Response("skip");

  let driverName = "السواق";
  if (ride.driver_id) {
    const { data: d } = await supabase.from("profiles")
      .select("name").eq("id", ride.driver_id).maybeSingle();
    if (d?.name) driverName = d.name;
  }

  let title = "";
  let body = "";
  if (ride.status === "accepted") {
    title = "السواق قبل طلبك";
    body = `${driverName} في الطريق إليك`;
  } else if (ride.status === "arrived") {
    title = "السواق وصل";
    body = `${driverName} عند نقطة الركوب`;
  } else if (ride.status === "completed") {
    title = "وصلت بالسلامة";
    body = `الأجرة ${ride.price} جنيه كاش للسواق`;
  } else {
    return new Response("skip");
  }

  const { data: subs } = await supabase.from("push_subscriptions")
    .select("id,endpoint,p256dh,auth_key,page_url")
    .eq("user_id", ride.customer_id);

  let sent = 0;
  await Promise.all((subs ?? []).map(async (sub) => {
    try {
      await webpush.sendNotification(
        { endpoint: sub.endpoint, keys: { p256dh: sub.p256dh, auth: sub.auth_key } },
        JSON.stringify({ title, body, url: sub.page_url ?? "/", rideId: ride.id }),
        { TTL: 300, urgency: "high" },
      );
      sent++;
    } catch (e) {
      const code = (e as { statusCode?: number }).statusCode;
      if (code === 404 || code === 410) {
        await supabase.from("push_subscriptions").delete().eq("id", sub.id);
      }
    }
  }));

  return new Response(JSON.stringify({ sent }), {
    headers: { "Content-Type": "application/json" },
  });
});
