# speakr (cluster OCI / oke)

Speakr com transcrição pela **API do Token Plan da Qwen** (`qwen-audio-3.0-asr-flash`).
Roda no cluster `oci-lag0` (OKE, nó arm64), exposto em `https://speakr.lag0.com.br`
pelo gateway Istio do cluster (`137.131.246.228`).

## Por que existe um adaptador (`qwen-asr`)

O Speakr fala com backends de ASR pelo contrato do WhisperX (`POST /asr`, multipart,
JSON `{text, segments, language}`). O Token Plan, por outro lado:

- só aceita a rota DashScope `multimodal-generation/generation`;
- só aceita **até 5 minutos de áudio por requisição**.

`harbor.lag0.com.br/library/qwen-asr-shim` faz essa tradução: recebe o arquivo no
contrato do WhisperX, corta em blocos de 4 min (em silêncios, quando há), transcreve
em paralelo (2 por vez) e devolve texto + segmentos com timestamps no tempo original.
Código: `git.lag0.com.br/antoniolago/qwen-asr-shim`.

## Segredos (não versionados)

Criados direto no cluster:

| Secret | Chaves |
|--------|--------|
| `speakr-env` | `SSO_CLIENT_ID`, `SSO_CLIENT_SECRET`, `ADMIN_PASSWORD`, `SECRET_KEY` |
| `qwen-asr` | `QWEN_API_KEY` (Token Plan, prefixo `sk-sp-`) |

## Operação

```bash
kubectl --context oci-lag0 -n speakr get pods,pvc
kubectl --context oci-lag0 -n speakr logs deploy/qwen-asr --tail=50
kubectl --context oci-lag0 -n speakr logs deploy/speakr --tail=50
```
