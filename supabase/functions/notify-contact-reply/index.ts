import "jsr:@supabase/functions-js/edge-runtime.d.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const resendKey = Deno.env.get("RESEND_API_KEY");
  const fromEmail = Deno.env.get("CONTACT_FROM_EMAIL");
  const siteUrl = Deno.env.get("SITE_URL");

  if (!supabaseUrl || !serviceKey || !resendKey || !fromEmail || !siteUrl) {
    return json({ error: "خدمة تنبيه البريد غير مكتملة الإعداد." }, 503);
  }

  const authHeader = req.headers.get("Authorization") || "";
  const accessToken = authHeader.replace(/^Bearer\s+/i, "");
  if (!accessToken || accessToken === authHeader) return json({ error: "Unauthorized" }, 401);

  try {
    const userResponse = await fetch(`${supabaseUrl}/auth/v1/user`, {
      headers: { apikey: serviceKey, Authorization: `Bearer ${accessToken}` },
    });
    if (!userResponse.ok) return json({ error: "جلسة الإدارة غير صالحة." }, 401);
    const user = await userResponse.json();

    const adminResponse = await fetch(
      `${supabaseUrl}/rest/v1/admin_users?user_id=eq.${encodeURIComponent(user.id)}&select=user_id&limit=1`,
      { headers: { apikey: serviceKey, Authorization: `Bearer ${serviceKey}` } },
    );
    if (!adminResponse.ok) return json({ error: "تعذر التحقق من صلاحيات الإدارة." }, 500);
    const admins = await adminResponse.json();
    if (!Array.isArray(admins) || admins.length === 0) return json({ error: "غير مصرح." }, 403);

    const payload = await req.json();
    const messageId = String(payload?.message_id || "");
    const token = String(payload?.token || "");
    if (!/^[0-9a-f-]{36}$/i.test(messageId) || !/^[0-9a-f]{64}$/.test(token)) {
      return json({ error: "بيانات المحادثة غير صالحة." }, 400);
    }

    const messageResponse = await fetch(
      `${supabaseUrl}/rest/v1/platform_contact_messages?id=eq.${encodeURIComponent(messageId)}&select=id,email,subject,owner_user_id,conversation_token_hash,conversation_token_expires_at`,
      { headers: { apikey: serviceKey, Authorization: `Bearer ${serviceKey}` } },
    );
    if (!messageResponse.ok) return json({ error: "تعذر تحميل بيانات الرسالة." }, 500);
    const messages = await messageResponse.json();
    const message = Array.isArray(messages) ? messages[0] : null;
    if (!message || message.owner_user_id) return json({ error: "هذه الخدمة مخصصة لرسائل الزوار غير الأعضاء." }, 400);

    // Only allow an email notification after this same admin has actually replied.
    const replyResponse = await fetch(
      `${supabaseUrl}/rest/v1/platform_contact_replies?message_id=eq.${encodeURIComponent(messageId)}&sender_type=eq.admin&sender_user_id=eq.${encodeURIComponent(user.id)}&select=id&order=created_at.desc&limit=1`,
      { headers: { apikey: serviceKey, Authorization: `Bearer ${serviceKey}` } },
    );
    if (!replyResponse.ok) return json({ error: "تعذر التحقق من الرد الإداري." }, 500);
    const adminReplies = await replyResponse.json();
    if (!Array.isArray(adminReplies) || adminReplies.length === 0) {
      return json({ error: "لا يمكن إرسال تنبيه قبل حفظ رد الإدارة داخل المحادثة." }, 409);
    }

    const tokenHash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token));
    const hashHex = Array.from(new Uint8Array(tokenHash), (b) => b.toString(16).padStart(2, "0")).join("");
    const updateResponse = await fetch(
      `${supabaseUrl}/rest/v1/platform_contact_messages?id=eq.${encodeURIComponent(messageId)}`,
      {
        method: "PATCH",
        headers: {
          apikey: serviceKey,
          Authorization: `Bearer ${serviceKey}`,
          "Content-Type": "application/json",
          Prefer: "return=minimal",
        },
        body: JSON.stringify({
          conversation_token_hash: hashHex,
          conversation_token_expires_at: new Date(Date.now() + 30 * 24 * 60 * 60 * 1000).toISOString(),
        }),
      },
    );
    if (!updateResponse.ok) return json({ error: "تعذر تحديث رابط المحادثة الآمن." }, 500);

    const base = new URL(siteUrl);
    if (base.protocol !== "https:") return json({ error: "يجب ضبط رابط الموقع باستخدام HTTPS." }, 500);
    base.searchParams.set("contact_message", messageId);
    base.searchParams.set("contact_token", token);
    base.hash = "contact";

    const safeSubject = String(message.subject || "رسالتك").replace(/[<>]/g, "");
    const emailResponse = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: { Authorization: `Bearer ${resendKey}`, "Content-Type": "application/json" },
      body: JSON.stringify({
        from: fromEmail,
        to: [message.email],
        subject: "وصل رد جديد من إدارة سيناريو وسيناريست",
        html: `<div dir="rtl" style="font-family:Arial,sans-serif;line-height:1.9;color:#222"><h2>وصل رد على رسالتك</h2><p>ردّت إدارة سيناريو وسيناريست على رسالتك: <strong>${safeSubject}</strong>.</p><p><a href="${base.toString()}" style="display:inline-block;padding:12px 18px;background:#b89545;color:#111;text-decoration:none;border-radius:6px">افتح المحادثة ورد من الموقع</a></p><p>الرابط صالح لمدة 30 يومًا، ويُحدّث عند إرسال تنبيه جديد.</p></div>`,
      }),
    });
    if (!emailResponse.ok) {
      const detail = await emailResponse.text();
      console.error("Resend error:", detail);
      // Restore the previous valid token if the provider rejects the email.
      await fetch(
        `${supabaseUrl}/rest/v1/platform_contact_messages?id=eq.${encodeURIComponent(messageId)}`,
        {
          method: "PATCH",
          headers: {
            apikey: serviceKey,
            Authorization: `Bearer ${serviceKey}`,
            "Content-Type": "application/json",
            Prefer: "return=minimal",
          },
          body: JSON.stringify({
            conversation_token_hash: message.conversation_token_hash,
            conversation_token_expires_at: message.conversation_token_expires_at,
          }),
        },
      );
      return json({ error: "تعذر إرسال البريد؛ احتفظنا برابط المحادثة السابق إذا كان لا يزال صالحًا." }, 502);
    }

    return json({ ok: true });
  } catch (error) {
    console.error("notify-contact-reply failed:", error);
    return json({ error: "حدث خطأ أثناء تجهيز تنبيه البريد." }, 500);
  }
});
