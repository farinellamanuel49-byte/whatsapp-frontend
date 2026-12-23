"use strict"

// Sceriffo Music — API account.
// Node puro (>=18), nessuna dipendenza. Persistenza in JSON su disco.
//
// Endpoint:
//   POST /api/account/register   {firstName,lastName,birthDate,username,email,password,passwordConfirm}
//   POST /api/account/login      {usernameOrEmail,password}
//   POST /api/account/logout     (Bearer token)
//   GET  /api/account/me         (Bearer token)
//   GET  /api/account/playlists  (Bearer token)
//   PUT  /api/account/playlists  (Bearer token)  {playlists:[...]}
//   GET  /api/account/oauth/:provider  → 501 fino a configurazione credenziali
//
// Variabili d'ambiente:
//   PORT (default 8090), DATA_FILE (default ./account-data.json),
//   API_KEY (se impostata, richiesta su tutte le rotte /api/account/*)
//   GOOGLE_CLIENT_IDS: client ID ammessi per il login Google
//     (web client ID, separati da virgola se più di uno)

const http = require("http")
const fs = require("fs")
const path = require("path")
const crypto = require("crypto")

const PORT = Number(process.env.PORT) || 8090
const DATA_FILE = process.env.DATA_FILE || path.join(__dirname, "account-data.json")
const API_KEY = process.env.API_KEY || ""
const GOOGLE_CLIENT_IDS = (process.env.GOOGLE_CLIENT_IDS ||
  "405846189224-vcn98t9dm09m2eeim3ndk3hdiof48tap.apps.googleusercontent.com," +
  "405846189224-r9b7dc6c7tsptai26em3rqfdfldgctqa.apps.googleusercontent.com")
  .split(",")
  .map((s) => s.trim())
  .filter(Boolean)

// Microsoft (Azure AD app registration — public client, PKCE)
const MS_CLIENT_ID = process.env.MICROSOFT_CLIENT_ID ||
  "3f82ebec-6a9b-413c-bb14-d694167f4a8e"
const MS_TENANT = process.env.MICROSOFT_TENANT || "common"
const MS_REDIRECT = process.env.MICROSOFT_REDIRECT_URI || "sceriffoauth://oauth"

// Facebook (Meta app — serve App Secret, solo backend)
const FB_APP_ID = process.env.FACEBOOK_APP_ID || ""
const FB_APP_SECRET = process.env.FACEBOOK_APP_SECRET || ""
const FB_REDIRECT = process.env.FACEBOOK_REDIRECT_URI ||
  "https://farinellamanuel49-byte.github.io/whatsapp-frontend/fb-callback.html"

// State OAuth monouso (anti CSRF), in memoria.
const oauthStates = new Map() // state -> scadenza ms

// ---------- Persistenza ----------

let db = { users: [], sessions: {}, playlists: {} }
try {
  db = JSON.parse(fs.readFileSync(DATA_FILE, "utf8"))
} catch (_) {}

let saveTimer = null
function save() {
  clearTimeout(saveTimer)
  saveTimer = setTimeout(() => {
    try {
      fs.writeFileSync(DATA_FILE, JSON.stringify(db))
    } catch (_) {}
  }, 300)
}

// ---------- Util ----------

function sendJson(res, status, payload) {
  res.writeHead(status, { "Content-Type": "application/json; charset=utf-8" })
  res.end(JSON.stringify(payload))
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    let data = ""
    req.on("data", (c) => {
      data += c
      if (data.length > 2_000_000) {
        reject(new Error("body troppo grande"))
        req.destroy()
      }
    })
    req.on("end", () => {
      try {
        resolve(data ? JSON.parse(data) : {})
      } catch (_) {
        reject(new Error("JSON non valido"))
      }
    })
    req.on("error", reject)
  })
}

function hashPassword(password, salt) {
  return crypto.scryptSync(password, salt, 64).toString("hex")
}

function safeEqual(a, b) {
  const ba = Buffer.from(String(a))
  const bb = Buffer.from(String(b))
  return ba.length === bb.length && crypto.timingSafeEqual(ba, bb)
}

function publicUser(u) {
  return {
    id: u.id,
    firstName: u.firstName,
    lastName: u.lastName,
    username: u.username,
    email: u.email,
    birthDate: u.birthDate,
    provider: u.provider || "local",
    createdAt: u.createdAt,
  }
}

function authUser(req) {
  const h = req.headers.authorization || ""
  const m = h.match(/^Bearer\s+(.+)$/i)
  if (!m) return null
  const s = db.sessions[m[1]]
  if (!s) return null
  return db.users.find((u) => u.id === s.userId) || null
}

const USERNAME_RE = /^[a-zA-Z0-9_]{3,20}$/
const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/

function ageFromBirthDate(birthDate) {
  const d = new Date(birthDate)
  if (isNaN(d.getTime())) return null
  const now = new Date()
  let age = now.getFullYear() - d.getFullYear()
  const m = now.getMonth() - d.getMonth()
  if (m < 0 || (m === 0 && now.getDate() < d.getDate())) age--
  return age
}

// ---------- OAuth helpers ----------

function newOAuthState() {
  const s = crypto.randomBytes(16).toString("hex")
  oauthStates.set(s, Date.now() + 10 * 60 * 1000)
  return s
}

function consumeOAuthState(s) {
  const exp = oauthStates.get(s)
  oauthStates.delete(s)
  return !!exp && exp > Date.now()
}

/// HTML che riporta l'esito del login all'app via deep link
/// sceriffo://auth?token=...&user=... oppure ?error=...
function finishOAuth(res, user, errorMsg) {
  const params = new URLSearchParams()
  if (errorMsg) {
    params.set("error", errorMsg)
  } else {
    const token = crypto.randomBytes(32).toString("hex")
    db.sessions[token] = { userId: user.id, createdAt: new Date().toISOString() }
    save()
    params.set("token", token)
    params.set("user", JSON.stringify(publicUser(user)))
  }
  const deepLink = `sceriffo://auth?${params.toString()}`
  res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" })
  res.end(`<!doctype html><meta charset="utf-8">
<title>Sceriffo Music</title>
<script>location.href=${JSON.stringify(deepLink)};</script>
<p>Accesso completato. Puoi chiudere questa pagina.</p>`)
}

/// Trova o crea l'utente per un login OAuth: match per provider+sub,
/// poi per email (collega account esistente).
function findOrCreateOAuthUser({ provider, sub, email, firstName, lastName }) {
  let user =
    db.users.find((u) => u.provider === provider && u.oauthSub === sub) ||
    db.users.find((u) => u.email.toLowerCase() === email.toLowerCase())
  if (!user) {
    const salt = crypto.randomBytes(16).toString("hex")
    user = {
      id: crypto.randomUUID(),
      firstName: firstName || email.split("@")[0],
      lastName: lastName || "-",
      birthDate: "",
      username: `${provider}_${sub.slice(0, 16)}`,
      email,
      salt,
      passwordHash: "",
      provider,
      oauthSub: sub,
      createdAt: new Date().toISOString(),
    }
    db.users.push(user)
    db.playlists[user.id] = []
    save()
  } else if (user.provider !== provider) {
    user.provider = provider
    user.oauthSub = sub
    save()
  }
  return user
}

// ---------- Route ----------

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, "http://localhost")
  // In IIS l'app può essere montata sotto alias "/account" (con un
  // rewrite /api/account/* → /account/*): accetta entrambi i prefissi.
  let p = url.pathname
  if (p === "/account" || p.startsWith("/account/")) {
    p = "/api/account" + p.slice("/account".length)
  }
  if (p === "/api/account") p = "/api/account/"

  if (!p.startsWith("/api/account/")) {
    return sendJson(res, 404, { error: "non trovato" })
  }
  if (API_KEY && req.headers["x-api-key"] !== API_KEY) {
    return sendJson(res, 401, { error: "API key mancante o errata" })
  }

  try {
    // --- Registrazione diretta ---
    if (p === "/api/account/register" && req.method === "POST") {
      const b = await readBody(req)
      const firstName = String(b.firstName || "").trim()
      const lastName = String(b.lastName || "").trim()
      const birthDate = String(b.birthDate || "")
      const username = String(b.username || "").trim()
      const email = String(b.email || "").trim().toLowerCase()
      const password = String(b.password || "")
      const passwordConfirm = String(b.passwordConfirm || "")

      if (!firstName || !lastName) return sendJson(res, 400, { error: "Nome e cognome obbligatori" })
      if (!USERNAME_RE.test(username)) {
        return sendJson(res, 400, { error: "Username: 3-20 caratteri, solo lettere, numeri e _" })
      }
      if (!EMAIL_RE.test(email)) return sendJson(res, 400, { error: "Email non valida" })
      if (password.length < 8) return sendJson(res, 400, { error: "Password: minimo 8 caratteri" })
      if (password !== passwordConfirm) return sendJson(res, 400, { error: "Le password non coincidono" })
      const age = ageFromBirthDate(birthDate)
      if (age === null) return sendJson(res, 400, { error: "Data di nascita non valida" })
      if (age < 14) return sendJson(res, 403, { error: "Devi avere almeno 14 anni" })
      if (age > 120) return sendJson(res, 400, { error: "Data di nascita non valida" })
      if (db.users.some((u) => u.username.toLowerCase() === username.toLowerCase())) {
        return sendJson(res, 409, { error: "Username già in uso" })
      }
      if (db.users.some((u) => u.email.toLowerCase() === email)) {
        return sendJson(res, 409, { error: "Email già registrata" })
      }

      const salt = crypto.randomBytes(16).toString("hex")
      const user = {
        id: crypto.randomUUID(),
        firstName,
        lastName,
        birthDate,
        username,
        email,
        salt,
        passwordHash: hashPassword(password, salt),
        provider: "local",
        createdAt: new Date().toISOString(),
      }
      db.users.push(user)
      db.playlists[user.id] = []
      save()

      const token = crypto.randomBytes(32).toString("hex")
      db.sessions[token] = { userId: user.id, createdAt: new Date().toISOString() }
      save()
      return sendJson(res, 201, { token, user: publicUser(user) })
    }

    // --- Login ---
    if (p === "/api/account/login" && req.method === "POST") {
      const b = await readBody(req)
      const who = String(b.usernameOrEmail || "").trim().toLowerCase()
      const password = String(b.password || "")
      const user = db.users.find(
        (u) => u.username.toLowerCase() === who || u.email.toLowerCase() === who,
      )
      if (!user || !user.passwordHash || !safeEqual(user.passwordHash, hashPassword(password, user.salt))) {
        return sendJson(res, 401, { error: "Credenziali non valide" })
      }
      const token = crypto.randomBytes(32).toString("hex")
      db.sessions[token] = { userId: user.id, createdAt: new Date().toISOString() }
      save()
      return sendJson(res, 200, { token, user: publicUser(user) })
    }

    // --- Logout ---
    if (p === "/api/account/logout" && req.method === "POST") {
      const h = req.headers.authorization || ""
      const m = h.match(/^Bearer\s+(.+)$/i)
      if (m && db.sessions[m[1]]) {
        delete db.sessions[m[1]]
        save()
      }
      return sendJson(res, 200, { ok: true })
    }

    // --- Login Google: l'app invia l'ID token di google_sign_in,
    // il server lo verifica su Google e crea/collega l'account ---
    if (p === "/api/account/oauth/google" && req.method === "POST") {
      if (GOOGLE_CLIENT_IDS.length === 0) {
        return sendJson(res, 501, { error: "Login Google non configurato" })
      }
      const b = await readBody(req)
      const idToken = String(b.idToken || "")
      if (!idToken) return sendJson(res, 400, { error: "idToken mancante" })

      let claims
      try {
        const r = await fetch(
          `https://oauth2.googleapis.com/tokeninfo?id_token=${encodeURIComponent(idToken)}`,
        )
        claims = await r.json()
      } catch (_) {
        return sendJson(res, 401, { error: "Token Google non verificabile" })
      }
      if (!claims || claims.error) {
        return sendJson(res, 401, { error: "Token Google non valido" })
      }
      if (!GOOGLE_CLIENT_IDS.includes(claims.aud)) {
        return sendJson(res, 401, { error: "Token emesso per un'altra app" })
      }
      if (claims.email_verified !== "true" && claims.email_verified !== true) {
        return sendJson(res, 401, { error: "Email Google non verificata" })
      }
      const email = String(claims.email || "").toLowerCase()
      const sub = String(claims.sub || "")
      if (!email || !sub) return sendJson(res, 401, { error: "Token senza email" })

      // Cerca account esistente: stessa email oppure stesso sub Google.
      let user = db.users.find(
        (u) => u.provider === "google" && u.oauthSub === sub,
      ) || db.users.find((u) => u.email.toLowerCase() === email)

      if (!user) {
        const name = String(claims.name || "").trim()
        const parts = name.split(/\s+/)
        const salt = crypto.randomBytes(16).toString("hex")
        user = {
          id: crypto.randomUUID(),
          firstName: parts[0] || email.split("@")[0],
          lastName: parts.slice(1).join(" ") || "-",
          birthDate: "",
          username: `g_${sub.slice(0, 16)}`,
          email,
          salt,
          passwordHash: "",
          provider: "google",
          oauthSub: sub,
          createdAt: new Date().toISOString(),
        }
        db.users.push(user)
        db.playlists[user.id] = []
        save()
      } else if (user.provider !== "google") {
        // Account locale esistente con la stessa email: collega Google.
        user.provider = "google"
        user.oauthSub = sub
        save()
      }

      const token = crypto.randomBytes(32).toString("hex")
      db.sessions[token] = { userId: user.id, createdAt: new Date().toISOString() }
      save()
      return sendJson(res, 200, { token, user: publicUser(user) })
    }

    // --- Microsoft (Azure AD): l'app fa OAuth2+PKCE da sola e ci
    // manda code+verifier; qui scambiamo il code per i token
    // (public client: niente secret) e validiamo l'identità ---
    if (p === "/api/account/oauth/microsoft/exchange" && req.method === "POST") {
      if (!MS_CLIENT_ID) {
        return sendJson(res, 501, { error: "Login Microsoft non configurato" })
      }
      const b = await readBody(req)
      const code = String(b.code || "")
      const verifier = String(b.codeVerifier || "")
      if (!code || !verifier) {
        return sendJson(res, 400, { error: "code o codeVerifier mancanti" })
      }
      try {
        const tokenResp = await fetch(
          `https://login.microsoftonline.com/${MS_TENANT}/oauth2/v2.0/token`,
          {
            method: "POST",
            headers: { "Content-Type": "application/x-www-form-urlencoded" },
            body: new URLSearchParams({
              client_id: MS_CLIENT_ID,
              code,
              redirect_uri: MS_REDIRECT,
              grant_type: "authorization_code",
              code_verifier: verifier,
              scope: "openid profile email",
            }),
          },
        )
        const tokens = await tokenResp.json()
        if (!tokens.access_token) {
          return sendJson(res, 401, {
            error: tokens.error_description ||
              tokens.error || "token Microsoft non ottenuto",
          })
        }
        const uiResp = await fetch("https://graph.microsoft.com/oidc/userinfo", {
          headers: { Authorization: `Bearer ${tokens.access_token}` },
        })
        const info = await uiResp.json()
        const sub = String(info.sub || info.oid || "")
        const email = String(
          info.email || info.preferred_username || `${sub}@outlook.local`,
        ).toLowerCase()
        if (!sub || !email) {
          return sendJson(res, 401, { error: "profilo Microsoft vuoto" })
        }
        const name = String(info.name || "").trim()
        const parts = name.split(/\s+/)
        const user = findOrCreateOAuthUser({
          provider: "microsoft",
          sub,
          email,
          firstName: parts[0] || "",
          lastName: parts.slice(1).join(" "),
        })
        const token = crypto.randomBytes(32).toString("hex")
        db.sessions[token] = { userId: user.id, createdAt: new Date().toISOString() }
        save()
        return sendJson(res, 200, { token, user: publicUser(user) })
      } catch (e) {
        return sendJson(res, 500, { error: e.message || "errore Microsoft" })
      }
    }

    // --- Facebook: l'app fa OAuth2 via browser (redirect su pagina
    // bounce HTTPS di GitHub Pages che rinvia a sceriffoauth://oauth)
    // e ci manda il code; qui scambiamo code→token con App Secret e
    // leggiamo il profilo da Graph API ---
    if (p === "/api/account/oauth/facebook/exchange" && req.method === "POST") {
      if (!FB_APP_ID || !FB_APP_SECRET) {
        return sendJson(res, 501, { error: "Login Facebook non configurato" })
      }
      const b = await readBody(req)
      const code = String(b.code || "")
      const verifier = String(b.codeVerifier || "")
      if (!code) {
        return sendJson(res, 400, { error: "code mancante" })
      }
      try {
        const tokenUrl = new URL(
          "https://graph.facebook.com/v21.0/oauth/access_token")
        tokenUrl.searchParams.set("client_id", FB_APP_ID)
        tokenUrl.searchParams.set("client_secret", FB_APP_SECRET)
        tokenUrl.searchParams.set("redirect_uri", FB_REDIRECT)
        tokenUrl.searchParams.set("code", code)
        if (verifier) tokenUrl.searchParams.set("code_verifier", verifier)
        const tokenResp = await fetch(tokenUrl)
        const tokens = await tokenResp.json()
        if (!tokens.access_token) {
          return sendJson(res, 401, {
            error: tokens.error?.message ||
              tokens.error_description || "token Facebook non ottenuto",
          })
        }
        const meUrl = new URL("https://graph.facebook.com/v21.0/me")
        meUrl.searchParams.set("fields", "id,name,email")
        meUrl.searchParams.set("access_token", tokens.access_token)
        const meResp = await fetch(meUrl)
        const info = await meResp.json()
        const sub = String(info.id || "")
        const email = String(info.email || "").toLowerCase() ||
          `${sub}@facebook.local`
        if (!sub) {
          return sendJson(res, 401, { error: "profilo Facebook vuoto" })
        }
        const name = String(info.name || "").trim()
        const parts = name.split(/\s+/)
        const user = findOrCreateOAuthUser({
          provider: "facebook",
          sub,
          email,
          firstName: parts[0] || "",
          lastName: parts.slice(1).join(" "),
        })
        const token = crypto.randomBytes(32).toString("hex")
        db.sessions[token] = { userId: user.id, createdAt: new Date().toISOString() }
        save()
        return sendJson(res, 200, { token, user: publicUser(user) })
      } catch (e) {
        return sendJson(res, 500, { error: e.message || "errore Facebook" })
      }
    }

    // --- OAuth provider generico: struttura pronta ---
    const oauthMatch = p.match(/^\/api\/account\/oauth\/([a-z]+)$/)
    if (oauthMatch && req.method === "GET") {
      const provider = oauthMatch[1]
      return sendJson(res, 501, {
        error: `Login ${provider} non ancora configurato`,
        provider,
      })
    }

    // --- Rotte autenticate ---
    const user = authUser(req)
    if (!user) return sendJson(res, 401, { error: "Non autenticato" })

    if (p === "/api/account/me" && req.method === "GET") {
      return sendJson(res, 200, { user: publicUser(user) })
    }

    if (p === "/api/account/playlists" && req.method === "GET") {
      return sendJson(res, 200, { playlists: db.playlists[user.id] || [] })
    }

    if (p === "/api/account/playlists" && req.method === "PUT") {
      const b = await readBody(req)
      const list = b.playlists
      if (!Array.isArray(list)) return sendJson(res, 400, { error: "playlists deve essere una lista" })
      // Sanitizzazione: solo campi noti, niente token/URL.
      db.playlists[user.id] = list.slice(0, 200).map((pl) => ({
        id: String(pl.id || "").slice(0, 64),
        name: String(pl.name || "Playlist").slice(0, 120),
        entries: Array.isArray(pl.entries) ? pl.entries.slice(0, 2000) : [],
      })).filter((pl) => pl.id)
      save()
      return sendJson(res, 200, { ok: true, count: db.playlists[user.id].length })
    }

    return sendJson(res, 404, { error: "non trovato" })
  } catch (e) {
    return sendJson(res, 500, { error: e.message || "errore interno" })
  }
})

server.listen(PORT, () => {
  console.log(`Sceriffo Music account API su http://0.0.0.0:${PORT}`)
})
