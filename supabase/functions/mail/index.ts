// 금샘탕 팬클럽: 비번 찾기 메일 보내기 (수파베이스 Edge Function, 이름은 mail)
// 비밀값은 이 파일에도, Edge Functions 설정에도 적지 않는다. 보내는 Gmail 과 앱 비밀번호는 매니저님이 페이지에서 연결하면 DB 의 Vault 에 잠긴다.
import nodemailer from 'npm:nodemailer@6'
const env = (k: string) => Deno.env.get(k) || ''
const HEAD = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, apikey, content-type', 'Content-Type': 'application/json' }
const say = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: HEAD })
type Box = { addr: string; pass: string }

async function rpc(fn: string, args: unknown) {
  const keys = env('SUPABASE_SECRET_KEYS'), key = keys ? JSON.parse(keys).default : env('SUPABASE_SERVICE_ROLE_KEY')
  const h: Record<string, string> = { apikey: key, 'Content-Type': 'application/json' }
  if (!key.startsWith('sb_')) h.Authorization = 'Bearer ' + key
  const r = await fetch(env('SUPABASE_URL') + '/rest/v1/rpc/' + fn, { method: 'POST', headers: h, body: JSON.stringify(args) })
  const b = await r.json().catch(() => null)
  if (!r.ok) throw new Error(b?.message || 'HTTP ' + r.status)
  return b
}
const mail = (b: Box, to: string, subject: string, text: string) => {
  const post = nodemailer.createTransport({ host: env('MAIL_HOST') || 'smtp.gmail.com', port: +(env('MAIL_PORT') || 465), secure: true, connectionTimeout: 15000, auth: { user: b.addr, pass: b.pass } })
  return post.sendMail({ from: { name: '금샘탕 팬클럽', address: b.addr }, to: { name: '', address: to }, subject, text: text + '\n\n금샘탕 팬클럽' }).finally(() => post.close())
}
const hello = (b: Box) => mail(b, b.addr, '[금샘탕 팬클럽] 시험 메일', '이 메일이 보이면 잘 연결된 거예요.\n비번 찾기 코드가 이 주소에서 나가게 돼요. 답장은 안 하셔도 돼요.')
const badLogin = (e: unknown) => (e as { code?: string })?.code === 'EAUTH'
/** 연결된 메일로 보낸다. Gmail 이 비밀번호를 거절하면 '끊김' 으로 적어서 매니저님께 보이게 한다. */
async function viaBox(f: (b: Box) => Promise<unknown>) {
  const b = await rpc('fc_sender_get', {}) as Box | null
  if (!b?.addr) throw new Error('NO_SENDER')
  try { await f(b) } catch (e) { if (badLogin(e)) await rpc('fc_sender_fail', { p_addr: b.addr }); throw e }
}
const send = (to: string, nick: string, code: string, find: boolean) => viaBox((b) => mail(b, to,
  find ? '[금샘탕 팬클럽] 비번 찾기 코드' : '[금샘탕 팬클럽] 이메일 확인 코드',
  `${nick}님, 안녕하세요.\n${find ? '아래 코드를 페이지에 넣고 새 비번을 정해주세요.' : '아래 코드를 페이지에 넣으면 비번 찾기용 이메일이 등록돼요.'}\n\n${code}\n\n10분 동안 한 번만 쓸 수 있어요.\n직접 요청하지 않으셨다면 이 메일은 무시하셔도 돼요. 비번은 바뀌지 않아요.`))
// 주소나 코드는 기록에 남기지 않는다
const oops = (e: unknown) => console.error('mail', (e as { code?: string })?.code || 'failed')

/** DB 가 정한 짧은 이유만 화면에 넘기고, 나머지는 뭉뚱그린다 */
const said = (e: unknown) => /^[A-Z_]{4,20}$/.test((e as Error)?.message) ? (e as Error).message : 'MAIL_FAIL'
Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: HEAD })
  let b: Record<string, string>
  try { b = await req.json() } catch { return say({ error: 'BAD_REQUEST' }, 400) }
  if (b?.a === 'find') {
    // 맞든 틀리든, 메일이 나가든 말든 바로 같은 답을 한다. 답이나 걸린 시간으로 누가 가입했는지 알 수 없게.
    const job = rpc('fc_code_send', { p_nick: String(b.nick || ''), p_mail: String(b.mail || '') }).then((r) => r.send && send(r.to, r.nick, r.code, true)).catch(oops)
    // deno-lint-ignore no-explicit-any
    ;(globalThis as any).EdgeRuntime?.waitUntil(job)
    return say({ ok: true })
  }
  if (b?.a === 'verify') {
    try {
      const r = await rpc('fc_mail_verify_send', { p_token: b.token, p_pin: String(b.pin || ''), p_mail: String(b.mail || '') })
      if (!r.send) return say({ ok: false, error: r.error })
      await send(r.to, r.nick, r.code, false)
      return say({ ok: true })
    } catch (e) { oops(e); return say({ ok: false, error: 'MAIL_FAIL' }) }
  }
  // 매니저님이 보내는 메일을 연결한다. 시험 메일이 정말 나간 다음에만 저장한다.
  if (b?.a === 'link') {
    const who = { p_token: b.token, p_pin: String(b.pin || '') }, box = { addr: String(b.addr || '').trim().toLowerCase(), pass: String(b.pass || '').replace(/\s/g, '') }
    try {
      if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(box.addr) || !/^[a-z0-9]{16}$/i.test(box.pass)) return say({ ok: false, error: 'APP_PASS' })
      const c = await rpc('fc_sender_check', who)
      if (!c.ok) return say(c)
      try { await hello(box) } catch (e) { oops(e); return say({ ok: false, error: badLogin(e) ? 'MAIL_AUTH' : 'MAIL_FAIL' }) }
      return say(await rpc('fc_sender_save', { ...who, p_addr: box.addr, p_pass: box.pass }))
    } catch (e) { oops(e); return say({ ok: false, error: said(e) }) }
  }
  if (b?.a === 'test') {
    try {
      const c = await rpc('fc_sender_test', { p_token: b.token })
      if (!c.ok) return say(c)
      await viaBox(async (x) => { await hello(x); await rpc('fc_sender_fixed', { p_addr: x.addr }) })
      return say({ ok: true })
    } catch (e) { oops(e); return say({ ok: false, error: badLogin(e) ? 'MAIL_AUTH' : said(e) }) }
  }
  return say({ error: 'BAD_REQUEST' }, 400)
})
