# Seafile (CE) — seafile.lag0.com.br

Servidor de arquivos/collaboração. **Community Edition**, imagem `seafileltd/seafile-mc:13.0.32`.

| Item | Valor |
|---|---|
| Namespace | `seafile` |
| URL | https://seafile.lag0.com.br (Istio `lag0-gateway` → Service `seafile:80`) |
| Dados | PVC `seafile-data` (1750Gi, NFS `large-storage`, montado em `/shared`) |
| Banco | `mariadb:10.11` (deploy `mariadb`, PVC `mariadb-data`) |
| Cache | `valkey/valkey:9.2.1-alpine` (protocolo Redis) — **desde a 13 o seaf-server não aceita memcached** |
| Login | OIDC via Pocket ID (`id.lag0.com.br`) + senha local só para admin (break-glass) |

## O que NÃO está no git (vive no PVC, em `/shared/seafile/conf/`)

O repo é público, então configuração com segredo fica no volume:

- **`seahub_settings.py`** — `SECRET_KEY`, `DATABASES`, `TIME_ZONE`, `CSRF_TRUSTED_ORIGINS`,
  bloco `ENABLE_OAUTH`/`OAUTH_*` (client id/secret do Pocket ID), `CLIENT_SSO_VIA_LOCAL_BROWSER`,
  `DISABLE_ADFS_USER_PWD_LOGIN`.
- **`.env`** — só `JWT_PRIVATE_KEY` (o `seafile.sh`/`seahub.sh` leem daí quando a env não traz a
  chave; assim a chave não vai pro GitHub).

Para ler/editar: `kubectl -n seafile exec deploy/seafile -- cat /shared/seafile/conf/seahub_settings.py`
(e `kubectl cp` de volta). Depois `kubectl -n seafile rollout restart deploy/seafile`.

## OIDC (Pocket ID)

- Client `Seafile` (`f51bef17-3077-41d1-8248-2635b9e44417`), callback
  **`https://seafile.lag0.com.br/oauth/callback/`** (com barra final, exatamente igual a
  `OAUTH_REDIRECT_URL`), confidential, sem PKCE.
- Seafile usa o módulo `seahub/oauth` (OAuth2 genérico) — funciona em CE; mapeamento:

```python
OAUTH_PROVIDER = 'pocket-id'
OAUTH_ATTRIBUTE_MAP = {"sub": (True, "uid"), "email": (False, "email"), "name": (False, "name")}
```

- O vínculo da conta é a tabela `seahub_db.social_auth_usersocialauth`
  (`username` = e-mail interno do Seafile, `provider` = `pocket-id`, `uid` = `sub` do Pocket ID).
  A conta admin é `antonio.clago@outlook.com`, embora o e-mail no Pocket ID seja outro — por isso
  a linha foi inserida à mão (o Seafile só linka sozinho quando o e-mail bate).
- `DISABLE_ADFS_USER_PWD_LOGIN = True` força SSO só para **não-admin** vinculado
  (`seahub/utils/auth.py`: `force_sso and not is_admin`); o admin mantém senha local.
- Login de cliente desktop (`CLIENT_SSO_VIA_LOCAL_BROWSER = True`): o SeaDrive abre
  `/client-sso/<token>/` no browser, o usuário confirma e o cliente pega o apiToken.

## Upgrade

Salto maior **é sempre degrau a degrau** (`upgrade_11.0_12.0.sh` → `upgrade_12.0_13.0.sh`); o
entrypoint da imagem roda os scripts automaticamente quando o `version-stamp` é menor.

> A Kustomization `seafile-ton` está com **`prune: false`**: remover um diretório do repo não
> apaga o objeto no cluster (foi assim que `memcached` e depois `redis` sobreviveram à troca).
> Depois de remover um recurso daqui, `kubectl delete` nele na mão.

1. Snapshot do NFS (`ssh ton00 'zfs snapshot zfspool@...'`) + `mysqldump` de `ccnet_db`,
   `seafile_db`, `seahub_db`.
2. Subir a imagem na versão major seguinte, observar `kubectl -n seafile logs deploy/seafile`:
   `Running scripts .../upgrade_x.y_z.w.sh` e `Upgraded your seafile server successfully`.
3. Validar `https://seafile.lag0.com.br/api2/server-info/` (campo `version`) e o login.
4. Repetir para o próximo degrau.

Notas da 12+ que quebram se ignoradas:

- Banco/cache/hostname vêm de **env** (`SEAFILE_MYSQL_DB_*`, `CACHE_PROVIDER`, `REDIS_*`,
  `SEAFILE_SERVER_HOSTNAME/PROTOCOL`); `SERVICE_URL`/`FILE_SERVER_ROOT` deixaram de existir —
  deixe as antigas fora do `seahub_settings.py` (elas ganham da config derivada).
- `strategy` do Deployment não pode ser `Recreate` (o objeto antigo tem `rollingUpdate` e o SSA
  recusa); o efeito é obtido com `maxSurge: 0` + `maxUnavailable: 1`.
- 13 exige cache no protocolo Redis no obj-cache e no repo-change-collector; sem ele o log
  cospe `Unsupported cache provider: memcached` e `Redis has not been set up`.
  O serviço é **valkey** (`valkey/valkey`), mas as env do Seafile seguem `CACHE_PROVIDER=redis`
  e `REDIS_HOST=valkey` — esses nomes são a config do app, não a implementação.

## Cliente

SeaDrive 3.0.27 (`seadrive-gui` + `seadrive-daemon`, repo nobara). Mount em `~/SeaDrive`,
autostart em `~/.config/autostart/seadrive.desktop`.

## Tema (CSS)

**Não existe mais CSS customizado no servidor.** O `CUSTOM_CSS` do `constance_config` tinha o
tema "Seafile Themes Blue Dark" (tpDESIGN, 2023), escrito para a UI Bootstrap antiga: na UI
React da 12/13 ele só sobrescrevia `body` e o container de navegação, e o resultado era
contraste quebrado — caixa branca atrás dos ícones da sidebar, texto/ícone do logo coberto,
"Área de trabalho" cortado. Foi esvaziado em 07/dez/2026.

O modo escuro é **nativo**: botão de lua no cabeçalho → `localStorage.sf_color_mode = dark`
e `data-bs-theme="dark"` no `<body>` (a preferência é por navegador, não por conta). Não
reintroduza um tema inteiro via `CUSTOM_CSS` — ele rompe a cada upgrade de major.

Se um dia precisar de CSS custom de verdade, o caminho é Administração → Settings → Custom CSS
(`/custom-css/`), e só com regras que usem as variáveis do tema, nunca reescrevendo `body`.
