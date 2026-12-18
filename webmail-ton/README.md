# Webmail (Bulwark) — webmail.lag0.com.br

Webmail JMAP nativo para o Stalwart, com login **OIDC via Pocket ID** (PKCE).
Bulwark fala JMAP direto com `mail.lag0.com.br` — nenhum IMAP no meio, e a senha
nunca passa pelo webmail (o browser usa o token do IdP).

```
browser ──https──► webmail.lag0.com.br (Cloudflare tunnel → istio lag0-gateway)
                        │
                        └─► bulwark:3000 (ton-cluster, ns webmail, PVC local-path)
                                │  JMAP (CORS permissivo)
                                └─► https://mail.lag0.com.br
browser ──OIDC──► id.lag0.com.br (Pocket ID, client `webmail`, grupo mail-users)
```

## Pontos que travam o setup

- **CORS no Stalwart**: o browser chama o JMAP direto, então o servidor precisa de
  `x:Http` com `usePermissiveCors: true` (singleton). Sem isso o preflight volta 204 sem
  `access-control-allow-origin` e o app fica em branco. Só vale depois de reiniciar o pod.
- **Issuer privado**: `id.lag0.com.br` resolve para o VIP interno do istio
  (`192.168.88.190`), então `OAUTH_ALLOW_PRIVATE_ENDPOINTS=true` é obrigatório — sem ele o
  Bulwark recusa o discovery por guard de SSRF.
- **RFC 8707**: o Stalwart espera `resource=https://mail.lag0.com.br` no `/authorize`;
  é o `OAUTH_RESOURCE`. Sem ele o authorize falha com `invalid_request`.
- **Client no Pocket ID**: público + PKCE, callbacks **com prefixo de locale**
  (`/pt/auth/callback`, `/en/auth/callback`, `/auth/callback`) — o Bulwark monta a URI com
  o idioma da UI, então registrar só a raiz falha com *redirect_uri ... is not registered*.
  `isGroupRestricted: true` + `allowed-user-groups: [mail-users]`, e o client tem de estar
  **linkado à API** `https://mail.lag0.com.br` (`PUT /api/apis/<id>/clients/<client>` com
  `userDelegatedAccess:true`), senão o `/authorize` com `resource=` devolve
  *The 'resource' or 'scope' parameter is invalid*. O `PUT /api/oidc/clients/{id}` **não grava
  `callbackUrls`** nesta versão — crie o client já com as callbacks no POST e confirme
  pelo `/authorize` (303 para `/interaction` = aceito; `error=You are not allowed to access
  this service` = grupo não ligado).
- **Persistência**: `/app/data` guarda config do admin e sessões; uid **1001** dentro da
  imagem. Em hostPath é preciso um initContainer que faça `chown -R 1001:1001`.

## O que o Stalwart precisa aceitar do Bulwark

O token do Bulwark é um JWT do Pocket ID cujo `aud` é
`[https://mail.lag0.com.br, https://id.lag0.com.br]` e cujo `scope` sai apenas
`openid profile email` — o IdP não emite os scopes `urn:ietf:params:oauth:scope:mail`
que o Stalwart usa como base de autorização. Duas mudanças no `Directory/Oidc` são
obrigatórias, e nenhuma das duas aparece como erro no webmail (só `401` no `/jmap`):

- `acceptedAudiences` precisa conter `https://mail.lag0.com.br` (o resource), senão o
  token é recusado por audience.
- `unscopedTokens: interoperable` — sem isso o Stalwart recusa com
  *Token carries none of the urn:ietf:params:oauth:scope… scopes and unscopedTokens is
  set to reject*. `interoperable` libera mail/contacts/calendars/files sem dar
  permissões de administração (use `full` só com audience estrita).
- `x:Account.externalId` = `sub` do usuário no Pocket ID, que é por onde o Stalwart liga
  o token à conta.

## Tempo de sessão

O Bulwark não guarda limite de sessão ativo: `policy.json` (limites de inatividade
`idleMinutes` e máximo `maxHours`, em **Admin > Organisation > Security**) não existe —
`/app/data/admin` só tem `admin.json` com o hash da senha do console.

Quem manda no tempo de login é o **client `webmail` no Pocket ID** (token lifetimes,
1 min a 365 dias, valem para tokens emitidos depois de salvar):

| campo (client) | valor atual | efeito |
|---|---|---|
| `accessTokenDurationMinutes` | **10080** (7 dias) | validade do JWT que o browser manda no JMAP |
| `refreshTokenDurationMinutes` | **129600** (90 dias) | inatividade máxima entre refreshes (cada refresh reinicia) |

O default do Pocket ID é 60 min / 30 dias — com 60 min o Bulwark tinha de renovar todo
o tempo, e uma renovação que falha (`Token refresh failed {"status":400,"error":"invalid_grant"}`,
visto no log do pod) derruba a sessão. Os campos mudam via
`PUT /api/admin/clients/22072015-e7e1-4433-bae7-68fb6e4b5091` (reenvie o objeto inteiro,
inclusive `callbackURLs`, `isGroupRestricted` e `launchURL`; depois refaça o
`PUT …/allowed-user-groups`, que o PUT zera). Confirme por um `/authorize` + `/api/oidc/token`
com PKCE: `expires_in` tem de voltar ~604800.

⚠️ **Sem `offline_access` no escopo, o grant morre com a sessão do Pocket ID.** O
`sessionDuration` do IdP está em **60 min** (`/api/admin/application-configuration`), e o
Pocket ID v3 revoga os grants de uma sessão encerrada (`EndBrowserSession`/`validateGrantSession`)
**a menos que tenham pedido `offline_access`** — o refresh volta `invalid_grant` ("The session
the grant was issued in has ended"), o `access_token` some do banco e o Stalwart passa a
receber 401 do `userinfo`. Resultado: logout a cada ~1h, independente das lifetimes acima.
Por isso o `OAUTH_SCOPES` do deployment inclui `offline_access`. Depois de mudar o env, é
preciso **um login novo** (o grant antigo continua sem offline e morre igual); confirme em
`oauth2_sessions` que o `requested_scope`/`granted_scope` do `webmail` traz `offline_access`.
Não é preciso mexer no `sessionDuration` (afetaria todos os apps do IdP).

## DNS

`webmail.lag0.com.br` → CNAME `cf.lag0.com.br` (proxied), o mesmo padrão dos outros apps
publicados pelo `lag0-gateway`. O certificado é o wildcard `*.lag0.com.br` já montado no
gateway — não há Certificate novo.

Cadeia completa (verificada): `webmail` → `cf` → `6f50e834-…cfargotunnel.com` (túnel
`nb-mgmt`) → ingress `*.lag0.com.br` → `istio-gateway` → VS `webmail/bulwark:3000`.

Como verificar de fora (não adianta `curl` da estação: o DNS local resolve `*.lag0.com.br`
para o VIP `192.168.88.190` e nunca toca a Cloudflare):

```bash
kubectl run probe-$RANDOM -n default --rm -i --restart=Never --image=curlimages/curl:8.10.1 \
  --command -- curl -sSI https://webmail.lag0.com.br | head -3      # espera HTTP/2 200 + x-powered-by: bulwarkmail.org
```

⚠️ **403 "Sorry, you have been blocked" em `curl` não é o webmail quebrado.** A Cloudflare
bloqueia requisições automatizadas vindas de IP de datacenter/egress do `ton-holanda`
(88.216.187.80) — o bloqueio vale para a zona inteira (`lag0.com.br`, `cf`, `backup`…), não só
para este host. Um navegador real do mesmo IP passa (o app abre em `/en/login` e o botão
`Entrar com SSO` leva a `id.lag0.com.br/interaction`). Teste de fumaça por HTTP só é válido
de um IP residencial/cluster (ton-cluster ou oci-lag0).


## Latência (medido em 06/dez/2026)

O Bulwark faz **JMAP do lado do cliente**: quem abre as conexões é o browser, não
o pod. O caminho público é `casa → Amsterdã (HAProxy da ton-holanda) → São Paulo`,
~390 ms de RTT por perna:

| medida | público (edge) | direto ao Stalwart (overlay) |
|---|---|---|
| TCP connect | 251 ms | 26 ms |
| handshake TLS | 844 ms | 103 ms |
| TTFB `/jmap/session` | 1251 ms | 151 ms |

Consequência prática: cada request do webmail custa ~1,2 s no browser de casa.

- O ns `mail-gw` (client NetBird + socat) resolve para as chamadas que saem do
  pod (rotas de admin/connector/remote-content/caldav/push). O browser continua
  indo pelo edge porque `mail.lag0.com.br` é DNS-only (25/993/465/587 precisam
  chegar na VPS).
- Para o browser ficar rápido sem mexer no resource OAuth, o caminho é um
  hostname só de JMAP publicado pelo túnel da Cloudflare (ex. `jmap.lag0.com.br`,
  proxied → istio) e apontar `JMAP_SERVER_URL` para ele; o `resource` do token
  continua `https://mail.lag0.com.br`. Não feito ainda.

## mail-gw (peer NetBird no cluster)

- ns próprio `mail-gw` com `pod-security.kubernetes.io/enforce=privileged` — o
  client NetBird precisa de `/dev/net/tun` e `privileged`. O ns `webmail` fica em
  `baseline` de propósito (é internet-facing).
- `socat` L4 em 443 → `<ip-atual-do-peer-stalwart>:443` (peer `stalwart-oci`). Não termina
  TLS: SNI e certificado continuam `mail.lag0.com.br`.
- ClusterIP fixo `10.253.243.200` + `hostAliases` no bulwark.
- Só agenda em `worker-0`/`worker-1`: o `worker-2` (Ubuntu) não tem
  `/dev/net/tun`.
- Identidade em PVC (`netbird-state`) para o peer não se multiplicar a cada
  restart; grupo `webmail-app` na policy `mail-edge-ingress` (443).
- Segredo `mail-gw/webmail-netbird` (setup key) vive fora do repo. Se o peer
  aparecer desconectado, cheque o NetBird da VPS (`ssh root@88.216.187.80 netbird
  status`): Signal caído = 0 peers e o webmail volta a esperar timeout.

## Admin

`ADMIN_PASSWORD` vem do Secret `bulwark-env` (ns webmail); o admin fica em
`https://webmail.lag0.com.br/admin`. Depois do primeiro boot o hash vai para
`admin.json` e a variável pode ser removida.
