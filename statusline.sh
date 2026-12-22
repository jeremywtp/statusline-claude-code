#!/bin/bash
# ============================================================================
# Claude Code Statusline — Be Hype / Digiflow Agency
# Developpeur : NeoZiboy
# Statusline 3 lignes : identite/git + metriques/contexte + usage hebdo
# Dependance : jq (sudo apt install -y jq)
# ============================================================================
set -euo pipefail

# Forcer le separateur decimal "." pour printf '%.Nf' (sinon echec en locale fr_FR
# qui attend "8,0" et fait tomber tous les pourcentages/couts a 0).
export LC_NUMERIC=C

# --- Lecture du JSON stdin (une seule fois ; rien a lire en mode --rafraichir) ---
INPUT=""
[ "${1:-}" = "--rafraichir" ] || INPUT=$(cat)

# --- Couleurs ANSI ---
# Palette 256 (codes >= 16) pour un rendu identique sur tous les terminaux.
# Les codes 16-couleurs (30-37 / 90-97) sont remappes par certains terminaux
# (cmux, Solarized, etc.) ce qui faisait ressortir le vert en jaune et le
# violet en violet pale. Les codes 256 sont fixes, pas configurables.
RST='\033[0m'
BOLD='\033[1m'
DIM='\033[2m'

RED='\033[38;5;196m'
GREEN='\033[38;5;40m'
YELLOW='\033[38;5;220m'
BLUE='\033[38;5;33m'
MAGENTA='\033[38;5;129m'
CYAN='\033[38;5;39m'
WHITE='\033[38;5;255m'
GRAY='\033[38;5;244m'

BRED='\033[38;5;203m'
BGREEN='\033[38;5;82m'
BYELLOW='\033[38;5;227m'
BCYAN='\033[38;5;51m'
ORANGE='\033[38;5;208m'
UMAGENTA='\033[38;5;201m'  # magenta vif — reserve a ultracode (effort "ultra")
GOLD='\033[38;5;214m'      # or/ambre — reserve a Fable / Mythos (5, 5.1 et 5.2, tier flagship au-dessus d'Opus)

# --- Separateur fin │ ---
SEP="${DIM}${GRAY} \xe2\x94\x82 ${RST}"

# --- Dossier du profil Claude : ~/.claude par defaut, ou celui d'un autre compte ---
# Un second compte tourne avec CLAUDE_CONFIG_DIR=<profil> (ex. ~/.claude-compte2). Ses
# fichiers durables (usage-session, week-session), ses identifiants Linux (.credentials.json)
# et ses reglages sont lus dans CE dossier ; ses JSONL aussi (projects/, souvent un lien
# symbolique vers ~/.claude/projects quand l'historique est partage entre comptes).
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
# Suffixe propre au profil : sha256 du chemin CLAUDE_CONFIG_DIR sur 8 caracteres, vide pour le
# profil par defaut. C'est le suffixe que Claude Code donne a l'entree Trousseau du profil sur
# macOS ("Claude Code-credentials-<8 hex>") ; il isole aussi les caches /tmp. Sans lui, le
# second compte afficherait le quota du premier.
_PROFILE_SUFFIX=""
if [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
  if command -v sha256sum >/dev/null 2>&1; then _PROFILE_HASH=$(printf '%s' "$CLAUDE_CONFIG_DIR" | sha256sum)
  else _PROFILE_HASH=$(printf '%s' "$CLAUDE_CONFIG_DIR" | shasum -a 256); fi
  _PROFILE_SUFFIX="-${_PROFILE_HASH:0:8}"
fi

# --- Prefixe caches /tmp/ isole par UID (multi-user safe) et par profil ---
_SL_PREFIX="/tmp/claude-sl-$(id -u 2>/dev/null || echo 0)${_PROFILE_SUFFIX}"

# ============================================================================
# RAFRAICHISSEMENT D'ARRIERE-PLAN
# Tout ce qui est lent ou sort sur le reseau se fait ici, hors du rendu : statut de Claude,
# API des quotas, lecture des JSONL pour les couts. Le rendu ne lit que des caches et reste
# immediat : Claude Code annule un rendu en cours des qu'un autre arrive, et un calcul fait
# dans le rendu etait perdu. Lance par le rendu (« statusline.sh --rafraichir <version> »),
# un seul a la fois par profil.
# ============================================================================
STATUS_CACHE="${_SL_PREFIX}-status-cache"
STATUS_CACHE_TTL=60

_status_stale() {
  [ ! -f "$STATUS_CACHE" ] && return 0
  [ $(($(date +%s) - $(stat -c %Y "$STATUS_CACHE" 2>/dev/null || echo 0))) -gt "$STATUS_CACHE_TTL" ]
}

USAGE_CACHE="${_SL_PREFIX}-usage-cache"
USAGE_CACHE_TTL=300
USAGE_BACKOFF_FILE="${_SL_PREFIX}-usage-backoff"
USAGE_BACKOFF_TTL=600
USAGE_SESSION_FILE="$CLAUDE_DIR/usage-session"

usage_cache_stale() {
  [ ! -f "$USAGE_CACHE" ] && return 0
  local now file_age
  now=$(date +%s)
  file_age=$(stat -c %Y "$USAGE_CACHE" 2>/dev/null || echo 0)
  [ $((now - file_age)) -gt "$USAGE_CACHE_TTL" ]
}

# Backoff actif apres un 429 : attendre 10 min avant de rappeler l'API (les couts, eux,
# continuent d'etre recalcules : ils ne viennent que des JSONL locaux)
usage_in_backoff() {
  [ ! -f "$USAGE_BACKOFF_FILE" ] && return 1
  local now file_age
  now=$(date +%s)
  file_age=$(stat -c %Y "$USAGE_BACKOFF_FILE" 2>/dev/null || echo 0)
  [ $((now - file_age)) -le "$USAGE_BACKOFF_TTL" ]
}

# Fichiers durables du profil (survivent aux purges de /tmp et aux redemarrages)
WEEK_SESSION_FILE="$CLAUDE_DIR/week-session"
EXTRACT_DIR="$CLAUDE_DIR/statusline-extraits/v1"   # changer v1 si le format des extraits change

refresh_status() {
  local _tmp
  # summary.json inclut incidents, composants et maintenances programmees
  _STATUS_JSON=$(curl -sf --max-time 3 "https://status.claude.com/api/v2/summary.json" 2>/dev/null) || _STATUS_JSON=""
  _tmp=$(mktemp "${_SL_PREFIX}-api-XXXXXX") || return 0
  if [ -n "$_STATUS_JSON" ] && echo "$_STATUS_JSON" | jq -r '
      # Severite des incidents non resolus
      (
        [.incidents // [] | .[] | select(.resolved_at == null) | .impact] |
        if any(. == "critical") then 4
        elif any(. == "major") then 3
        elif any(. == "minor") then 2
        else 0 end
      ) as $inc |
      # Severite des composants (pire etat)
      (
        [.components // [] | .[] | .status] |
        if any(. == "major_outage") then 4
        elif any(. == "partial_outage") then 3
        elif any(. == "degraded_performance") then 2
        elif any(. == "under_maintenance") then -1
        else 0 end
      ) as $comp |
      # Maintenance en cours
      (
        [.scheduled_maintenances // [] | .[] | select(.status == "in_progress")] | length > 0
      ) as $maint |
      # Priorite : pire severite, puis maintenance
      if ($inc >= $comp and $inc > 0) then
        (if $inc >= 4 then "critical" elif $inc >= 3 then "major" else "minor" end)
      elif $comp > 0 then
        (if $comp >= 4 then "critical" elif $comp >= 3 then "major" else "minor" end)
      elif $comp == -1 or $maint then "maintenance"
      else "none" end
    ' > "$_tmp" 2>/dev/null && [ -s "$_tmp" ]; then
    mv -f "$_tmp" "$STATUS_CACHE" 2>/dev/null || true
  else
    # Pas de reponse : garder le dernier etat connu, nouvel essai dans 60 s
    rm -f "$_tmp"
    [ ! -f "$STATUS_CACHE" ] || touch "$STATUS_CACHE" 2>/dev/null || true
  fi
}

# --- Extraction d'un JSONL ---
# Un enregistrement par LIGNE JSONL (cle reqId nue, la dedup par requete se fait plus
# bas : derniere ligne = compteurs definitifs), portant un tableau attempts des tentatives
# facturables. Cas normal : 1 tentative = usage de premier niveau. Cas fallback cote
# serveur (refus Fable / Opus 5 a 5.6 / Sonnet 5.5 et 5.6 -> modele de repli) : usage.iterations est le
# registre officiel de facturation, chaque tentative etant facturee au tarif de SON modele et
# a SA vitesse (un repli peut surcharger speed ; a defaut, speed de la requete). Une tentative
# sans aucun output (refus avant le premier token) n'est pas facturee, de meme qu'un refus sec
# (stop_reason refusal sans output) hors fallback -> attempts vide, ce qui neutralise aussi
# les lignes de streaming intermediaires de la meme requete.
# Lecture ligne par ligne (-R + fromjson?) : une ligne tronquee, celle qu'une session est en
# train d'ecrire, est ignoree au lieu d'arreter la lecture du fichier.
EXTRACT_JQ='
  fromjson? | select(type == "object" and .type == "assistant" and .timestamp != null and .message.model != null) |
  .message.model as $m | (.message.usage.speed // "standard") as $sp |
  (.message.usage.iterations // []) as $its |
  {ts: .timestamp, reqId: (.requestId // ""),
   web_search: (.message.usage.server_tool_use.web_search_requests // 0),
   attempts: (
     if ($its | length) > 1 then
       [ $its[] | select((.output_tokens // 0) > 0) |
         {model: (.model // $m), speed: (.speed // $sp),
          input: (.input_tokens // 0), output: (.output_tokens // 0),
          cache_5m: (.cache_creation.ephemeral_5m_input_tokens // 0),
          cache_1h: (.cache_creation.ephemeral_1h_input_tokens // 0),
          cache_read: (.cache_read_input_tokens // 0)} ]
     elif ((.message.stop_reason // "") == "refusal") and ((.message.usage.output_tokens // 0) == 0) then
       []
     else
       [ .message.usage |
         {model: $m, speed: $sp,
          input: (.input_tokens // 0), output: (.output_tokens // 0),
          cache_5m: (.cache_creation.ephemeral_5m_input_tokens // 0),
          cache_1h: (.cache_creation.ephemeral_1h_input_tokens // 0),
          cache_read: (.cache_read_input_tokens // 0)} ]
     end)}'

# Prix officiels Anthropic (USD / MTok) — verifies le 22/12/2026 sur
# platform.claude.com/docs/en/about-claude/pricing (Fable 5.2, Fable 5.1, Fable 5, Opus 5.6,
# Opus 5.5, Opus 5, Opus 4.8, Sonnet 5.6, Sonnet 5.5, Sonnet 5, Haiku 5.5 inclus). Dernier
# recoupement avec le catalogue embarque de Claude Code (pricing_tiers) : 2.1.322, le 10/11/2026 ;
# il n est plus lisible dans les binaires recents (constate sur 2.1.352 a 2.1.355). Regle des
# caches : write 5 min = x1.25 input, write 1h = x2 input, read = x0.1 input, sauf Fable 5.2 /
# 5.1 et Mythos 5.2 / 5.1 (read x0.025) et Opus 5.6 / 5.5 et Sonnet 5.6 / 5.5 (read x0.05). En
# fast mode, les memes multiplicateurs de cache s'appliquent au tarif input fast. Haiku 5.5 est
# le seul modele a tarif par palier de longueur de prompt (tout x5 au-dela de 100K tokens de
# prompt, output compris) : le palier est evalue par tentative, exactement comme le fait Claude
# Code pour cost.total_cost_usd.
# Source UNIQUE partagee par les couts 7j et 5h : le jq de refresh_usage l'injecte telle
# quelle (chaine shell simple quote : pas d'apostrophe dans les commentaires jq).
# Etape 1 : dedup par requete (le streaming ecrit plusieurs lignes JSONL par requete, seule
# la derniere porte les compteurs definitifs). Etape 2 : une entree par tentative facturable
# (attempts), le web search etant rattache a la derniere tentative, celle qui a servi la
# reponse. Etape 3 : tarif par modele.
COST_MAP_JQ='
    group_by(.reqId) | map(last) |
    [ .[] | . as $r | $r.attempts | to_entries[] |
      .value + {web_search: (if .key == (($r.attempts | length) - 1) then $r.web_search else 0 end)} ] |
    map(
      .input as $in | .output as $out |
      .cache_5m as $c5 | .cache_1h as $c1 |
      .cache_read as $cr | (.web_search // 0) as $ws |
      # Web search cote serveur : $10 / 1000 requetes quel que soit le modele (web fetch gratuit).
      ($ws * 0.01) +
      if (.model // "" | test("fable-5-2|mythos-5-2")) then
        # Fable 5.2 / Mythos 5.2 (sortis le 09/11/2026, cible de l alias fable de Claude Code) :
        # standard $8/$40 (20 % sous Fable 5.1), caches write $10 / $16, cache read x0.025
        # ($0.20). Premier Fable a fast mode : $16/$80 (x2), caches $20 / $32 / $0.40 (page de
        # prix et tarifs fast en dur dans le binaire Claude Code 2.1.322 ; non mesure en session
        # reelle, le fast mode se payant en credits d usage). Ecart mesure contre
        # cost.total_cost_usd sur une session reelle standard (4 requetes, $0.8031958) : 0 %.
        # Doit rester AVANT fable|mythos, qui le facturerait au tarif Fable 5 ($10/$50, cache
        # read $1).
        if .speed == "fast" then
          ($in*16 + $out*80 + $c5*20 + $c1*32 + $cr*0.4) / 1000000
        else
          ($in*8 + $out*40 + $c5*10 + $c1*16 + $cr*0.2) / 1000000
        end
      elif (.model // "" | test("fable-5-1|mythos-5-1")) then
        # Fable 5.1 / Mythos 5.1 (sortis le 01/09/2026) : memes $10/$50 et caches write que
        # Fable 5, mais cache read a $0.25 (x0.025, taux reconduit sur Fable 5.2). Pas de fast mode.
        ($in*10 + $out*50 + $c5*12.5 + $c1*20 + $cr*0.25) / 1000000
      elif (.model // "" | test("fable|mythos")) then
        # Fable 5 / Mythos 5 (et tout autre Fable / Mythos non reconnu) : tarif unique $10/$50
        # (pas de fast mode). Caches = multiplicateurs officiels (x1.25 / x2 / x0.1) sur le
        # tarif input. Un futur Fable est a revalider a chaque sortie (5.1 puis 5.2 ont change
        # le cache read, 5.2 le tarif de base et le fast mode).
        ($in*10 + $out*50 + $c5*12.5 + $c1*20 + $cr*1) / 1000000
      elif (.model // "" | test("opus-5-[56]")) then
        # Opus 5.6 (sorti le 21/12/2026, cible de l alias opus de Claude Code) et Opus 5.5 (sorti
        # le 22/09/2026) : memes tarifs, standard $4/$20, fast $8/$40 (x2). Caches write aux
        # multiplicateurs officiels (x1.25 / x2) mais cache read a x0.05 au lieu de x0.1 :
        # $0.20 en standard, $0.40 en fast. Ecart mesure sur Opus 5.6 contre
        # cost.total_cost_usd sur une session reelle standard (4 requetes, $0.3377772) : 0 %,
        # contre +33,1 % au tarif Opus 5. Fast d Opus 5.6 : page de prix, non mesure.
        # Doit rester AVANT opus-5, qui les capturerait.
        if .speed == "fast" then
          ($in*8 + $out*40 + $c5*10 + $c1*16 + $cr*0.4) / 1000000
        else
          ($in*4 + $out*20 + $c5*5 + $c1*8 + $cr*0.2) / 1000000
        end
      elif (.model // "" | test("opus-5|opus-4-8")) then
        # Opus 5 et Opus 4.8 : memes tarifs, standard $5/$25 et fast $10/$50
        # (fast 3x moins cher que celui de 4.6/4.7 a $30/$150). Le fast d Opus 4.8 est retire
        # depuis le 30/11/2026, son tarif ne sert plus que pour les messages historiques.
        # Caches = multiplicateurs officiels (x1.25 / x2 / x0.1) sur le prix input.
        if .speed == "fast" then
          ($in*10 + $out*50 + $c5*12.5 + $c1*20 + $cr*1) / 1000000
        else
          ($in*5 + $out*25 + $c5*6.25 + $c1*10 + $cr*0.5) / 1000000
        end
      elif (.model // "" | test("opus-4-[567]")) then
        # Opus 4.5 / 4.6 / 4.7 : standard $5/$25. Le fast $30/$150 est retire (4.7 renvoie une
        # erreur, 4.6 tourne en standard avec usage.speed = standard, 4.5 ne l a jamais eu) :
        # la sous-branche fast ne sert plus que pour d eventuels messages historiques.
        if .speed == "fast" then
          ($in*30 + $out*150 + $c5*37.5 + $c1*60 + $cr*3) / 1000000
        else
          ($in*5 + $out*25 + $c5*6.25 + $c1*10 + $cr*0.5) / 1000000
        end
      elif (.model // "" | test("opus-4-[01]($|[-@])|opus-4($|[-@]2025)")) then
        # Opus 4 (claude-opus-4-20250514) et Opus 4.1 (claude-opus-4-1-20250805) : tarif legacy
        # $15/$75. Retires le 15/06 et le 05/08/2026, conserves pour les messages historiques.
        # Le separateur @ couvre les IDs Google Cloud (claude-opus-4-1@20250805), la fin de
        # chaine les alias sans date du catalogue Claude Code (claude-opus-4, claude-opus-4-0,
        # claude-opus-4-1), qui tombaient sinon dans la branche opus generique a $5/$25.
        ($in*15 + $out*75 + $c5*18.75 + $c1*30 + $cr*1.5) / 1000000
      elif (.model // "" | test("opus")) then
        # Tout autre Opus (futur opus-4-9, opus-6...) : hypothese au tarif Opus 4.5 a 5 ($5/$25,
        # fast x2 comme Opus 5 / 4.8), a revalider a chaque sortie (un opus-5-x autre que 5.5
        # et 5.6 est capture plus haut par opus-5, fast compris).
        # Les seuls Opus legacy ($15/$75) sont captures explicitement juste au-dessus.
        if .speed == "fast" then
          ($in*10 + $out*50 + $c5*12.5 + $c1*20 + $cr*1) / 1000000
        else
          ($in*5 + $out*25 + $c5*6.25 + $c1*10 + $cr*0.5) / 1000000
        end
      elif (.model // "" | test("haiku-5-5")) then
        # Haiku 5.5 (sorti le 07/10/2026, cible de l alias haiku de Claude Code) : premier modele
        # a tarif par palier de longueur de prompt. Prompt <= 100K tokens : $0.10/$0.50, caches
        # $0.125 / $0.20 / $0.01 (multiplicateurs standards x1.25 / x2 / x0.1). Prompt > 100K :
        # tout x5, output compris : $0.50/$2.50, caches $0.625 / $1 / $0.05. Le prompt = input +
        # cache read + cache write (5 min et 1h), compare STRICTEMENT a 100 000, requete par
        # requete (tentative par tentative), comme Claude Code (longPrompt.abovePromptTokens).
        # Ecart mesure contre cost.total_cost_usd sur deux sessions reelles, une sous et une
        # au-dessus du palier : 0 %. Pas de fast mode, pas de repli de refus. Doit rester AVANT
        # haiku, qui le facturerait au tarif Haiku 4.5.
        if ($in + $cr + $c5 + $c1) > 100000 then
          ($in*0.5 + $out*2.5 + $c5*0.625 + $c1*1 + $cr*0.05) / 1000000
        else
          ($in*0.1 + $out*0.5 + $c5*0.125 + $c1*0.2 + $cr*0.01) / 1000000
        end
      elif (.model // "" | test("haiku")) then
        # Haiku 4.5 (et tout autre Haiku non reconnu) : $1/$5. Haiku 3.5 ($0.80/$4) et Haiku 3 sont
        # retires depuis fevrier / avril 2026. Haiku 5.5 est capture juste au-dessus.
        ($in*1 + $out*5 + $c5*1.25 + $c1*2 + $cr*0.1) / 1000000
      elif (.model // "" | test("sonnet-5-[56]")) then
        # Sonnet 5.6 (sorti le 21/12/2026, cible de l alias sonnet de Claude Code) et Sonnet 5.5
        # (sorti le 28/09/2026) : $2/$10 et caches write $2.50 / $4 comme Sonnet 5, mais cache
        # read a x0.05 ($0.10) au lieu de x0.1 ($0.20). Pas de fast mode.
        # Sonnet 5.6 : ecart mesure contre cost.total_cost_usd sur une session reelle (4 requetes,
        # $0.1701385) : 0 %, contre +6,5 % au tarif Sonnet 5.
        # Sonnet 5.5 : baisse du read annoncee par Anthropic le 07/10/2026 (notes de version de la
        # plateforme : de $0.20 a $0.10), integree ici le 10/11/2026 (palier
        # tier_2_10_cache_read_0_10 du catalogue Claude Code). Ecart mesure contre cost.total_cost_usd sur une session reelle
        # (4 requetes, $0.1546946) : 0 %, contre +8,6 % au tarif Sonnet 5.
        # Doit rester AVANT sonnet-5, qui les capturerait.
        ($in*2 + $out*10 + $c5*2.5 + $c1*4 + $cr*0.1) / 1000000
      elif (.model // "" | test("sonnet-5")) then
        # Sonnet 5 (et tout futur sonnet-5-x non reconnu) : $2/$10. Le tarif de lancement
        # (annonce jusqu au 31/08/2026) est devenu le tarif standard, la hausse a $3/$15 prevue
        # le 01/09/2026 est annulee. Sonnet 5.6 et 5.5 sont captures juste au-dessus.
        # Pas de fast mode. Caches = multiplicateurs officiels (x1.25 / x2 / x0.1).
        ($in*2 + $out*10 + $c5*2.5 + $c1*4 + $cr*0.2) / 1000000
      else
        # Fallback general : Sonnet 4.6 / 4.5 et tout ID non reconnu, $3/$15.
        ($in*3 + $out*15 + $c5*3.75 + $c1*6 + $cr*0.3) / 1000000
      end
    ) | add // 0
'

# Ecriture puis renommage : un rendu ne lit jamais un cache a moitie ecrit
write_usage_cache() {
  local _tmp
  _tmp=$(mktemp "${_SL_PREFIX}-api-XXXXXX") || return 0
  echo "$1" > "$_tmp" 2>/dev/null && mv -f "$_tmp" "$USAGE_CACHE" 2>/dev/null || rm -f "$_tmp"
}

refresh_usage() {
  # Recuperer le cache precedent pour fallback
  PREV_USAGE=""; PREV_WEEK_COST="0"; PREV_BLOCK_COST="0"
  if [ -f "$USAGE_CACHE" ]; then
    PREV_USAGE=$(cat "$USAGE_CACHE" 2>/dev/null) || PREV_USAGE=""
    PREV_WEEK_COST=$(echo "$PREV_USAGE" | awk -F'|' '{print $6}') || PREV_WEEK_COST="0"
    PREV_BLOCK_COST=$(echo "$PREV_USAGE" | awk -F'|' '{print $7}') || PREV_BLOCK_COST="0"
  fi

  # --- Appel API OAuth usage (sauf pendant le backoff d'un 429 : jeton non lu, API non appelee) ---
  # Source du token : .credentials.json (Linux/WSL) ou Keychain (defaut macOS).
  OAUTH_TOKEN=""
  if ! usage_in_backoff && [ -f "$CLAUDE_DIR/.credentials.json" ]; then
    OAUTH_TOKEN=$(jq -r '.claudeAiOauth.accessToken // ""' "$CLAUDE_DIR/.credentials.json" 2>/dev/null) || OAUTH_TOKEN=""
  fi
  if ! usage_in_backoff && [ -z "$OAUTH_TOKEN" ] && [ "$(uname)" = "Darwin" ]; then
    # Claude Code stocke le token dans le Keychain par defaut sur macOS, dans une entree
    # propre a chaque profil : jamais de repli sur celle du profil par defaut pour un autre compte.
    _KC_JSON=$(security find-generic-password -s "Claude Code-credentials${_PROFILE_SUFFIX}" -a "$USER" -w 2>/dev/null) || _KC_JSON=""
    if [ -n "$_KC_JSON" ]; then
      OAUTH_TOKEN=$(printf '%s' "$_KC_JSON" | jq -r '.claudeAiOauth.accessToken // ""' 2>/dev/null) || OAUTH_TOKEN=""
    fi
  fi
  API_RESP=""
  API_HTTP=0

  _fetch_usage() {
    local _tmp_file
    _tmp_file=$(mktemp "${_SL_PREFIX}-api-XXXXXX")
    API_HTTP=$(curl -s --max-time 5 -o "$_tmp_file" -w "%{http_code}" \
      -H "Accept: application/json" \
      -H "Content-Type: application/json" \
      -H "Authorization: Bearer $OAUTH_TOKEN" \
      -H "anthropic-beta: oauth-2025-04-20" \
      -H "User-Agent: claude-code/${VERSION}" \
      "https://api.anthropic.com/api/oauth/usage" 2>/dev/null) || API_HTTP=0
    API_RESP=$(cat "$_tmp_file" 2>/dev/null) || API_RESP=""
    rm -f "$_tmp_file"
  }

  if [ -n "$OAUTH_TOKEN" ]; then
    _fetch_usage
    # Sur 429 : activer le backoff de 10 min
    if [ "$API_HTTP" = "429" ]; then
      touch "$USAGE_BACKOFF_FILE" 2>/dev/null || true
    fi
  fi

  # Valider que la reponse est bien le JSON de /api/oauth/usage : un objet portant au
  # moins une des cles five_hour / seven_day / limits. Ne PAS exiger un five_hour non
  # null : depuis le 31/10/2026 l'API renvoie "five_hour": null sur Max 20x quand le
  # compte n'a pas de fenetre 5h en cours (Claude Code lui-meme documente ce champ
  # comme optionnel, present seulement tant que l'API le rapporte). L'ancien test
  # `jq -e '.five_hour'` rejetait alors toute la reponse et figeait les pourcentages
  # sur le dernier cache (0 % partout).
  API_OK=0
  if [ "$API_HTTP" = "200" ] && echo "$API_RESP" | jq -e 'type == "object" and (has("five_hour") or has("seven_day") or has("limits"))' > /dev/null 2>&1; then
    API_OK=1
    USAGE_DATA=$(echo "$API_RESP" | jq -r '
      [
        # Quota 5h : chaine vide si l API ne rapporte pas de fenetre 5h (segment masque)
        (.five_hour.utilization // "" | tostring),
        (.five_hour.resets_at // "" | tostring),
        # Quota 7j : seven_day, sinon l entree weekly_all du tableau limits
        (.seven_day.utilization // ([.limits[]? | select(.kind == "weekly_all")] | first | .percent) // 0 | tostring),
        (.seven_day.resets_at // ([.limits[]? | select(.kind == "weekly_all")] | first | .resets_at) // "" | tostring),
        # Quota 7j dedie a Fable : entree weekly_scoped du tableau limits dont
        # le scope model vise Fable. Chaine vide si absente (segment masque).
        ([.limits[]? | select(.kind == "weekly_scoped" and ((.scope.model.display_name // "") | test("fable"; "i")))] | first | .percent // "" | tostring)
      ] | join("|")
    ' 2>/dev/null) || USAGE_DATA="||0||"
    # Fenetre 5h deja echue (resets_at passe) : Claude Code la traite comme absente, on
    # fait pareil (sinon timer a -- et bloc 5h englobant toute la semaine). Un epoch a 0
    # (date -d indisponible) ne blanchit rien.
    _R5_ISO=$(echo "$USAGE_DATA" | awk -F'|' '{print $2}')
    if [ -n "$_R5_ISO" ]; then
      _R5_EPOCH=$(date -d "$_R5_ISO" +%s 2>/dev/null || echo 0)
      if [ "$_R5_EPOCH" -gt 0 ] && [ "$_R5_EPOCH" -le "$(date +%s)" ]; then
        USAGE_DATA=$(echo "$USAGE_DATA" | awk -F'|' '{OFS="|"; $1=""; $2=""; print}')
      fi
    fi
    # Persister dans le fichier durable (survit aux purges /tmp et reboots)
    echo "$USAGE_DATA" > "$USAGE_SESSION_FILE" 2>/dev/null || true
  else
    # API echouee : chaine de fallback
    # 1) Cache /tmp precedent
    # 2) Fichier durable ~/.claude/usage-session
    # 3) Vide / zeros (premier lancement uniquement)
    if [ -n "$PREV_USAGE" ]; then
      USAGE_DATA=$(echo "$PREV_USAGE" | awk -F'|' '{OFS="|"; print $1,$2,$3,$4,$5}') || USAGE_DATA="||0||"
    elif [ -f "$USAGE_SESSION_FILE" ]; then
      USAGE_DATA=$(cat "$USAGE_SESSION_FILE" 2>/dev/null) || USAGE_DATA="||0||"
    else
      USAGE_DATA="||0||"
    fi
  fi

  # Pourcentages disponibles tout de suite, avec les couts precedents : le calcul des couts
  # peut prendre du temps au premier passage, et un arret en route ne doit pas faire
  # rappeler l'API au rendu suivant.
  write_usage_cache "${USAGE_DATA}|${PREV_WEEK_COST:-0}|${PREV_BLOCK_COST:-0}"

  # --- Couts session : calcul independant (JSONL locaux, pas l'API) ---
  RESET_7D_RAW=""
  RESET_5H_RAW=""
  WEEK_START=""
  WEEK_COST=""
  BLOCK_COST=""

  # Extraire resets_at de l'API si disponible (champs 2 et 4 de USAGE_DATA, deja
  # normalises : fenetre 5h echue blanchie, repli weekly_all pour le 7j), sinon du cache
  if [ "$API_OK" = "1" ]; then
    RESET_5H_RAW=$(echo "$USAGE_DATA" | awk -F'|' '{print $2}')
    RESET_7D_RAW=$(echo "$USAGE_DATA" | awk -F'|' '{print $4}')
  fi

  # Fallback : utiliser le fichier week-session existant
  if [ -z "$RESET_7D_RAW" ] && [ -f "$WEEK_SESSION_FILE" ]; then
    IFS='|' read -r RESET_7D_RAW WEEK_START < "$WEEK_SESSION_FILE" 2>/dev/null || true
  fi

  # Fallback 5h (API en echec seulement) : cache precedent → fichier durable → approximation.
  # Quand l'API a repondu sans fenetre 5h, on ne repeche PAS une vieille fenetre en cache.
  if [ "$API_OK" != "1" ] && [ -z "$RESET_5H_RAW" ] && [ -n "$PREV_USAGE" ]; then
    RESET_5H_RAW=$(echo "$PREV_USAGE" | awk -F'|' '{print $2}')
  fi
  if [ "$API_OK" != "1" ] && [ -z "$RESET_5H_RAW" ] && [ -f "$USAGE_SESSION_FILE" ]; then
    RESET_5H_RAW=$(awk -F'|' '{print $2}' "$USAGE_SESSION_FILE" 2>/dev/null)
  fi
  # Une fenetre 5h en cache deja echue n'est plus une fenetre : la garder attribuerait
  # toute la semaine au bloc 5h (cout 5h == cout 7j). Repli sur la fenetre glissante.
  if [ -n "$RESET_5H_RAW" ]; then
    _R5_EPOCH=$(date -d "$RESET_5H_RAW" +%s 2>/dev/null || echo 0)
    if [ "$_R5_EPOCH" -gt 0 ] && [ "$_R5_EPOCH" -le "$(date +%s)" ]; then
      RESET_5H_RAW=""
    fi
  fi

  if [ -n "$RESET_7D_RAW" ]; then
    NOW_EPOCH=$(date +%s)

    if [ -f "$WEEK_SESSION_FILE" ] && [ -z "$WEEK_START" ]; then
      IFS='|' read -r STORED_RESET STORED_WEEK_START < "$WEEK_SESSION_FILE" 2>/dev/null || true
      STORED_RESET_EPOCH=$(date -d "$STORED_RESET" +%s 2>/dev/null || echo 0)

      # Regen si : (a) reset stocke depasse, (b) premier run, OU (c) l'API retourne
      # un resets_at different (reset server-side anticipe par Anthropic).
      if [ "$RESET_7D_RAW" != "$STORED_RESET" ] || [ "$NOW_EPOCH" -ge "$STORED_RESET_EPOCH" ] || [ "$STORED_RESET_EPOCH" = "0" ]; then
        WEEK_START=$(date -u -d "$RESET_7D_RAW - 7 days" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "")
        echo "${RESET_7D_RAW}|${WEEK_START}" > "$WEEK_SESSION_FILE" 2>/dev/null || true
      else
        WEEK_START="$STORED_WEEK_START"
      fi
    elif [ -z "$WEEK_START" ]; then
      WEEK_START=$(date -u -d "$RESET_7D_RAW - 7 days" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "")
      echo "${RESET_7D_RAW}|${WEEK_START}" > "$WEEK_SESSION_FILE" 2>/dev/null || true
    fi
  fi

  if [ -n "$WEEK_START" ]; then
    # Un extrait par JSONL, refait seulement quand le JSONL a change : apres le premier passage,
    # seules les sessions en cours sont relues (relire toute la semaine prenait 29 s pour 6,6 Go,
    # et Claude Code annulait le rendu avant la fin : chiffres figes, API rappelee en boucle).
    # L'extrait prend la date du DEBUT du passage : une ecriture arrivee pendant la lecture le
    # fera relire au passage suivant.
    mkdir -p -m 700 "$EXTRACT_DIR" 2>/dev/null || true
    _REF=$(mktemp "${_SL_PREFIX}-api-XXXXXX") || _REF=""
    while IFS= read -r -d '' _f; do
      _x="$EXTRACT_DIR/${_f#"$CLAUDE_DIR/projects/"}.x"
      if [ ! -e "$_x" ] || [ "$_f" -nt "$_x" ]; then
        [ -d "${_x%/*}" ] || mkdir -p "${_x%/*}" 2>/dev/null || true
        grep -F '"type":"assistant"' "$_f" 2>/dev/null | jq -cR "$EXTRACT_JQ" > "$_x.tmp" 2>/dev/null || true
        [ -z "$_REF" ] || touch -r "$_REF" "$_x.tmp" 2>/dev/null || true
        mv -f "$_x.tmp" "$_x" 2>/dev/null || true
      fi
    done < <(find "$CLAUDE_DIR/projects/" -name '*.jsonl' -mtime -7 -print0 2>/dev/null)
    [ -z "$_REF" ] || rm -f "$_REF"
    # Extraits des transcriptions sorties de la fenetre
    find "$EXTRACT_DIR/" -name '*.x' -mtime +8 -delete 2>/dev/null || true
    find "$EXTRACT_DIR/" -mindepth 1 -type d -empty -delete 2>/dev/null || true

    # --- Debut de la fenetre 5h ---
    BLOCK_START=""
    if [ -n "$RESET_5H_RAW" ]; then
      BLOCK_START=$(date -u -d "$RESET_5H_RAW - 5 hours" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "")
    else
      # Approximation : fenetre glissante de 5h depuis maintenant
      BLOCK_START=$(date -u -d "now - 5 hours" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "")
    fi

    # --- Couts 7j et 5h en une seule lecture des extraits ---
    _COSTS=$(find "$EXTRACT_DIR/" -name '*.x' -exec cat {} + 2>/dev/null | jq -rs --arg tw "$WEEK_START" --arg tb "$BLOCK_START" \
      "def cout: $COST_MAP_JQ; [ .[] | select(.ts > \$tw) ] as \$w |
       \"\(\$w | cout)|\(if \$tb == \"\" then 0 else ([ \$w[] | select(.ts > \$tb) ] | cout) end)\"" 2>/dev/null) || _COSTS=""
    IFS='|' read -r WEEK_COST BLOCK_COST <<< "$_COSTS" || true
  fi

  # Fallback : si le calcul a echoue (valeur vide, un vrai $0 reste $0), garder les couts
  # precedents
  WEEK_COST="${WEEK_COST:-${PREV_WEEK_COST:-0}}"
  BLOCK_COST="${BLOCK_COST:-${PREV_BLOCK_COST:-0}}"

  USAGE_DATA="${USAGE_DATA}|${WEEK_COST}|${BLOCK_COST}"

  # Toujours ecrire les 7 champs dans le cache
  write_usage_cache "$USAGE_DATA"
}

# --- Verrou : un seul rafraichissement a la fois ---
# mkdir est atomique sur tous les OS, sans dependance a flock(1), absent de macOS. Le verrou
# porte le PID et la date : il est repris si le processus n'existe plus, ou apres 15 min.
REFRESH_LOCK_DIR="${_SL_PREFIX}-rafraichir.lock.d"

refresh_running() {
  local pid="" ts="" now
  [ -d "$REFRESH_LOCK_DIR" ] || return 1
  now=$(date +%s)
  read -r pid ts < "$REFRESH_LOCK_DIR/pid" 2>/dev/null || true
  if ! [[ "$pid" =~ ^[1-9][0-9]*$ && "$ts" =~ ^[1-9][0-9]*$ ]]; then
    # Verrou tout juste cree, PID pas encore ecrit
    ts=$(stat -c %Y "$REFRESH_LOCK_DIR" 2>/dev/null || echo 0)
    [ $((now - ts)) -lt 10 ]
    return
  fi
  [ $((now - ts)) -lt 900 ] && kill -0 "$pid" 2>/dev/null
}

rafraichir() {
  if ! mkdir "$REFRESH_LOCK_DIR" 2>/dev/null; then
    refresh_running && return 0
    rm -f "$REFRESH_LOCK_DIR/pid" 2>/dev/null
    rmdir "$REFRESH_LOCK_DIR" 2>/dev/null
    mkdir "$REFRESH_LOCK_DIR" 2>/dev/null || return 0
  fi
  echo "$$ $(date +%s)" > "$REFRESH_LOCK_DIR/pid"
  trap 'rm -f "$REFRESH_LOCK_DIR/pid" 2>/dev/null; rmdir "$REFRESH_LOCK_DIR" 2>/dev/null' EXIT
  # Priorite basse : la lecture des JSONL ne doit rien prendre aux sessions en cours
  renice -n 10 "$$" >/dev/null 2>&1 || true
  # Fichiers temporaires d'un rafraichissement interrompu (dont ceux de l'ancienne version, qui
  # calculait dans le rendu). Trailing slash obligatoire : sur macOS /tmp est un symlink
  # (-> private/tmp) que find ne dereference pas sans lui.
  find "${_SL_PREFIX%/*}/" -maxdepth 1 -type f \( -name "${_SL_PREFIX##*/}-week-raw-*" -o -name "${_SL_PREFIX##*/}-api-*" \) -mmin +15 -delete 2>/dev/null
  if _status_stale; then refresh_status; fi
  if usage_cache_stale; then refresh_usage; fi
  return 0
}

if [ "${1:-}" = "--rafraichir" ]; then
  VERSION="${2:-0}"
  rafraichir || true   # « || true » : leve errexit dans tout le rafraichissement
  exit 0
fi

# Lance par le rendu quand un cache est perime. « set -m » donne au processus son propre
# groupe (macOS n'a pas setsid) : il survit a l'annulation du rendu. Descripteurs fermes :
# Claude Code n'attend pas sa fin.
lancer_rafraichissement() {
  { _status_stale || usage_cache_stale; } || return 0
  if refresh_running; then return 0; fi
  ( set -m; "$BASH" "${BASH_SOURCE[0]}" --rafraichir "$VERSION" </dev/null >/dev/null 2>&1 & ) >/dev/null 2>&1 || true
}

# --- Extraction JSON en un seul appel jq ---
# Bug fix : eval "" retourne 0, donc le fallback || ne s'execute jamais.
# On stocke la sortie jq d'abord, puis on teste si elle est non-vide.
MODEL_NAME="---"; DIR="."; VERSION="---"; COST=0; DURATION_MS=0; CTX_PCT=0
AGENT_NAME=""; VIM_MODE=""; TRANSCRIPT_PATH=""; EFFORT_STDIN=""; FAST_STDIN=""

# FAST_STDIN : test explicite de null, car l'operateur // de jq traite false comme
# absent (un fast mode coupe doit rester "false", pas une chaine vide).
_JQ_OUT=$(echo "$INPUT" | jq -r '
  @sh "MODEL_NAME=\(.model.display_name // "---")",
  @sh "DIR=\(.workspace.current_dir // .cwd // ".")",
  @sh "VERSION=\(.version // "---")",
  @sh "COST=\(.cost.total_cost_usd // 0)",
  @sh "DURATION_MS=\(.cost.total_duration_ms // 0)",
  @sh "CTX_PCT=\(.context_window.used_percentage // 0)",
  @sh "AGENT_NAME=\(.agent.name // "")",
  @sh "VIM_MODE=\(.vim.mode // "")",
  @sh "TRANSCRIPT_PATH=\(.transcript_path // "")",
  @sh "EFFORT_STDIN=\(.effort.level // "")",
  @sh "FAST_STDIN=\(if .fast_mode == null then "" else (.fast_mode | tostring) end)"
' 2>/dev/null) || true

[ -n "$_JQ_OUT" ] && eval "$_JQ_OUT"

# --- Nom du projet ---
PROJECT="${DIR##*/}"

# --- Pourcentage contexte (entier) ---
CTX_PCT_INT=$(printf '%.0f' "$CTX_PCT" 2>/dev/null) || CTX_PCT_INT=0

# --- Couleur du modele ---
case "$MODEL_NAME" in
  *Fable*|*fable*|*Mythos*|*mythos*) MC="$GOLD" ;;
  *Opus*|*opus*)     MC="$MAGENTA" ;;
  *Sonnet*|*sonnet*) MC="$BLUE" ;;
  *Haiku*|*haiku*)   MC="$CYAN" ;;
  *)                 MC="$WHITE" ;;
esac

# ============================================================================
# GIT : cache par repertoire avec TTL de 5 secondes
# ============================================================================
GIT_CACHE_KEY="${_SL_PREFIX}-git-$(printf '%s' "$DIR" | cksum 2>/dev/null | cut -d' ' -f1 || echo 'default')"
GIT_CACHE_TTL=5

git_cache_stale() {
  [ ! -f "$GIT_CACHE_KEY" ] && return 0
  local now file_age
  now=$(date +%s)
  file_age=$(stat -c %Y "$GIT_CACHE_KEY" 2>/dev/null || echo 0)
  [ $((now - file_age)) -gt "$GIT_CACHE_TTL" ]
}

GIT_BRANCH=""
GIT_STAGED=0
GIT_MODIFIED=0
GIT_UNTRACKED=0
GIT_AHEAD=0
GIT_BEHIND=0
GIT_AVAILABLE=false

if git_cache_stale; then
  if git -C "$DIR" --no-optional-locks rev-parse --git-dir > /dev/null 2>&1; then
    GIT_BRANCH=$(git -C "$DIR" --no-optional-locks rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")
    GIT_STAGED=$(git -C "$DIR" --no-optional-locks diff --cached --name-only 2>/dev/null | wc -l | tr -d ' ')
    GIT_MODIFIED=$(git -C "$DIR" --no-optional-locks diff --name-only 2>/dev/null | wc -l | tr -d ' ')
    GIT_UNTRACKED=$(git -C "$DIR" --no-optional-locks ls-files --others --exclude-standard 2>/dev/null | wc -l | tr -d ' ')
    # Ahead/behind vs upstream tracke (silencieux si pas d'upstream)
    if git -C "$DIR" --no-optional-locks rev-parse --abbrev-ref '@{u}' > /dev/null 2>&1; then
      read -r GIT_AHEAD GIT_BEHIND < <(git -C "$DIR" --no-optional-locks rev-list --left-right --count HEAD...@{u} 2>/dev/null) || true
      GIT_AHEAD=${GIT_AHEAD:-0}
      GIT_BEHIND=${GIT_BEHIND:-0}
    fi
    GIT_AVAILABLE=true
  fi
  echo "${GIT_AVAILABLE}|${GIT_BRANCH}|${GIT_STAGED}|${GIT_MODIFIED}|${GIT_UNTRACKED}|${GIT_AHEAD}|${GIT_BEHIND}" > "$GIT_CACHE_KEY" 2>/dev/null || true
else
  IFS='|' read -r GIT_AVAILABLE GIT_BRANCH GIT_STAGED GIT_MODIFIED GIT_UNTRACKED GIT_AHEAD GIT_BEHIND < "$GIT_CACHE_KEY" 2>/dev/null || true
  GIT_AHEAD=${GIT_AHEAD:-0}
  GIT_BEHIND=${GIT_BEHIND:-0}
fi

# --- Auto-fetch background ---
# Si > 5 min depuis le dernier fetch ET upstream tracke, lance "git fetch" en
# detache. Le rendu n'attend pas (& disown). Lock par repo via cksum du DIR.
FETCH_LOCK="${_SL_PREFIX}-fetch-$(printf '%s' "$DIR" | cksum 2>/dev/null | cut -d' ' -f1 || echo 'default')"
FETCH_TTL=300
fetch_stale() {
  [ ! -f "$FETCH_LOCK" ] && return 0
  local now age
  now=$(date +%s)
  age=$(stat -c %Y "$FETCH_LOCK" 2>/dev/null || echo 0)
  [ $((now - age)) -gt "$FETCH_TTL" ]
}
if [ "$GIT_AVAILABLE" = "true" ] && fetch_stale; then
  if git -C "$DIR" --no-optional-locks rev-parse --abbrev-ref '@{u}' > /dev/null 2>&1; then
    touch "$FETCH_LOCK" 2>/dev/null || true
    ( git -C "$DIR" --no-optional-locks fetch --quiet --no-tags 2>/dev/null ) & disown 2>/dev/null || true
  fi
fi

# --- Segment git ---
GIT_SEGMENT=""
if [ "$GIT_AVAILABLE" = "true" ] && [ -n "$GIT_BRANCH" ]; then
  GIT_SEGMENT="$(printf '%b' "${SEP}${BCYAN}")* ${GIT_BRANCH}$(printf '%b' "${RST}")"

  GIT_PARTS=""
  [ "$GIT_STAGED" -gt 0 ] 2>/dev/null && GIT_PARTS="${GIT_PARTS}$(printf '%b' " ${BGREEN}+${GIT_STAGED}${RST}")"
  [ "$GIT_MODIFIED" -gt 0 ] 2>/dev/null && GIT_PARTS="${GIT_PARTS}$(printf '%b' " ${BYELLOW}~${GIT_MODIFIED}${RST}")"
  [ "$GIT_UNTRACKED" -gt 0 ] 2>/dev/null && GIT_PARTS="${GIT_PARTS}$(printf '%b' " ${RED}?${GIT_UNTRACKED}${RST}")"
  [ "$GIT_AHEAD" -gt 0 ] 2>/dev/null && GIT_PARTS="${GIT_PARTS}$(printf '%b' " ${CYAN}↑${GIT_AHEAD}${RST}")"
  [ "$GIT_BEHIND" -gt 0 ] 2>/dev/null && GIT_PARTS="${GIT_PARTS}$(printf '%b' " ${BYELLOW}↓${GIT_BEHIND}${RST}")"

  [ -n "$GIT_PARTS" ] && GIT_SEGMENT="${GIT_SEGMENT}${GIT_PARTS}"
fi

# ============================================================================
# LIGNE 1 : Modele | Fast | Effort | Agent | Vim | Projet | Version | Status
# ============================================================================
LINE1="$(printf '%b' "${BOLD}${MC}")${MODEL_NAME}$(printf '%b' "${RST}")"

# Indicateurs Fast mode + Effort level
# Fast mode — source canonique : .fast_mode du JSON stdin, valeur LIVE de la session
# (false sur un modele sans fast mode meme si /fast est memorise : seuls Fable 5.2 /
# Mythos 5.2, Opus 5.6 (Google Cloud seulement a sa sortie), Opus 5.5 et Opus 5 l'ont, celui
# d'Opus 4.8 etant retire depuis le 30/11/2026 ; sur Fable 5.2 il ne s'active que par un
# /fast lance sur ce modele). Fallback settings.json si Claude Code est trop ancien pour
# exposer ce champ.
if [ -n "$FAST_STDIN" ]; then
  FAST_MODE="$FAST_STDIN"
else
  FAST_MODE=$(jq -r '.fastMode // false' "$CLAUDE_DIR/settings.json" 2>/dev/null) || FAST_MODE="false"
fi

# Effort level — source canonique : .effort.level du JSON stdin. Valeur LIVE
# resolue par Claude Code (reflete /effort en cours de session, et "ultra" =
# ultracode). Absente si le modele ne supporte pas l'effort (Haiku) ou si Claude
# Code est trop ancien pour exposer ce champ → fallback historique. Les trois
# sources sont lues dans l'ordre settings.json, transcript, env var : chacune
# ecrase la precedente, donc la preseance reelle est l'inverse de l'ordre de
# lecture → env var > transcript > settings.json.
if [ -n "$EFFORT_STDIN" ]; then
  EFFORT_LEVEL="$EFFORT_STDIN"
  # ultracode est rendu "xhigh" dans le stdin (mapping interne de Claude Code) :
  # le champ .effort.level ne le distingue PAS d'un vrai xhigh. On leve l'ambiguite
  # uniquement dans ce cas, via le dernier /effort du transcript ("ultracode").
  if [ "$EFFORT_STDIN" = "xhigh" ] && [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ]; then
    _LAST_EFFORT=$(grep -oP 'local-command-stdout>Set effort level to \K\w+(?=[^<>]{0,200}</local-command-stdout>)' "$TRANSCRIPT_PATH" 2>/dev/null | tail -1) || _LAST_EFFORT=""
    [ "$_LAST_EFFORT" = "ultracode" ] && EFFORT_LEVEL="ultracode"
  fi
else
  EFFORT_LEVEL=$(jq -r '.effortLevel // "default"' "$CLAUDE_DIR/settings.json" 2>/dev/null) || EFFORT_LEVEL="default"
  # Claude Code ecrit deux formats dans local-command-stdout selon que le niveau
  # est persistant ou session-only :
  #   - low/medium/high/xhigh : "Set effort level to <X>: <description>"
  #   - max                   : "Set effort level to max (this session only): ..."
  # Lookahead 200 chars : tolere le suffixe variable, anti-faux-positif.
  if [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ]; then
    _LIVE_EFFORT=$(grep -oP 'local-command-stdout>Set effort level to \K\w+(?=[^<>]{0,200}</local-command-stdout>)' "$TRANSCRIPT_PATH" 2>/dev/null | tail -1) || _LIVE_EFFORT=""
    [ -z "$_LIVE_EFFORT" ] && _LIVE_EFFORT=$(grep -ioP 'local-command-stdout>(?:current )?effort level: \K\w+(?=[^<>]{0,50}</local-command-stdout>)' "$TRANSCRIPT_PATH" 2>/dev/null | tail -1) || true
    [ -n "$_LIVE_EFFORT" ] && EFFORT_LEVEL="$_LIVE_EFFORT"
  fi
  # Env var CLAUDE_CODE_EFFORT_LEVEL : override absolu cote Claude Code.
  if [ -n "${CLAUDE_CODE_EFFORT_LEVEL:-}" ]; then
    EFFORT_LEVEL="$CLAUDE_CODE_EFFORT_LEVEL"
  fi
fi
if [ "$FAST_MODE" = "true" ]; then
  LINE1="${LINE1} $(printf '%b' "${BYELLOW}\xe2\x9a\xa1${RST}")"
fi

# Barres verticales style signal pour l'effort level
# Haiku 4.5 et anterieurs : aucune barre (pas de niveau d'effort) | Fable / Mythos (5, 5.1 et
# 5.2) + Opus (toutes versions) + Sonnet 5 / 5.5 / 5.6 + Haiku 5.5 : echelle 5 niveaux (xhigh dispo
# des Opus 4.7, sur Fable / Mythos, sur Sonnet 5 / 5.5 / 5.6 et sur Haiku 5.5) | Sonnet 4.6 & autres :
# 4 niveaux. On matche tous les Opus plutot qu'une version precise : future-proof (4.8, 4.9...)
# et sans piege de comparaison de version (4.10 < 4.7 en flottant). Les Opus < 4.7 n'emettent
# jamais xhigh, donc la 4e graduation reste inutilisee pour eux. Sonnet 5 est le premier Sonnet
# a supporter xhigh (5 niveaux) ; le motif "Sonnet 5" capture aussi "Sonnet 5.5" et "Sonnet 5.6"
# (display_name de claude-sonnet-5-5 et claude-sonnet-5-6). Haiku 5.5 (display_name
# "Haiku 5.5", sorti le 07/10/2026) est le premier Haiku a effort (low a max, xhigh compris, defaut medium) : son motif "Haiku 5" est
# teste dans la branche 5 niveaux, AVANT le motif Haiku generique qui masque les barres.
BAR_CHAR="\xe2\x96\x8c"  # ▌ left half block
case "$MODEL_NAME" in
  *Fable*|*fable*|*Mythos*|*mythos*|*Opus*|*opus*|*"Sonnet 5"*|*"sonnet 5"*|*"Haiku 5"*|*"haiku 5"*)
    # 5 niveaux : low, medium, high, xhigh, max
    case "$EFFORT_LEVEL" in
      low)     LINE1="${LINE1} $(printf '%b' "${CYAN}${BAR_CHAR}${DIM}${GRAY}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${RST}")" ;;
      high)    LINE1="${LINE1} $(printf '%b' "${BRED}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${DIM}${GRAY}${BAR_CHAR}${BAR_CHAR}${RST}")" ;;
      xhigh)   LINE1="${LINE1} $(printf '%b' "${ORANGE}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${DIM}${GRAY}${BAR_CHAR}${RST}")" ;;
      max)     LINE1="${LINE1} $(printf '%b' "${MAGENTA}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${RST}")" ;;
      ultra|ultracode) LINE1="${LINE1} $(printf '%b' "${UMAGENTA}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${RST} ${UMAGENTA}\xe2\x9c\xa6${RST}")" ;;
      *)       LINE1="${LINE1} $(printf '%b' "${BYELLOW}${BAR_CHAR}${BAR_CHAR}${DIM}${GRAY}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${RST}")" ;;
    esac
    ;;
  *Haiku*|*haiku*)
    : # pas d'indicateur d'effort sur Haiku 4.5 et anterieurs (Haiku 5.5 est capture au-dessus)
    ;;
  *)
    # 4 niveaux : low, medium, high, max (xhigh fallback sur high)
    case "$EFFORT_LEVEL" in
      low)         LINE1="${LINE1} $(printf '%b' "${CYAN}${BAR_CHAR}${DIM}${GRAY}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${RST}")" ;;
      high|xhigh)  LINE1="${LINE1} $(printf '%b' "${BRED}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${DIM}${GRAY}${BAR_CHAR}${RST}")" ;;
      max)         LINE1="${LINE1} $(printf '%b' "${MAGENTA}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${RST}")" ;;
      ultra|ultracode) LINE1="${LINE1} $(printf '%b' "${UMAGENTA}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${BAR_CHAR}${RST} ${UMAGENTA}\xe2\x9c\xa6${RST}")" ;;
      *)           LINE1="${LINE1} $(printf '%b' "${BYELLOW}${BAR_CHAR}${BAR_CHAR}${DIM}${GRAY}${BAR_CHAR}${BAR_CHAR}${RST}")" ;;
    esac
    ;;
esac

# Agent (si present)
[ -n "$AGENT_NAME" ] && LINE1="${LINE1} $(printf '%b' "${DIM}${GRAY}")@${AGENT_NAME}$(printf '%b' "${RST}")"

# Vim mode (si present)
if [ -n "$VIM_MODE" ]; then
  case "$VIM_MODE" in
    NORMAL) LINE1="${LINE1} $(printf '%b' "${GREEN}[N]${RST}")" ;;
    INSERT) LINE1="${LINE1} $(printf '%b' "${YELLOW}[I]${RST}")" ;;
  esac
fi

# Projet
LINE1="${LINE1}$(printf '%b' "${SEP}${WHITE}${BOLD}")${PROJECT}$(printf '%b' "${RST}")"

# Version
LINE1="${LINE1}$(printf '%b' "${SEP}${DIM}${GRAY}")v${VERSION}$(printf '%b' "${RST}")"

# Status Claude (status.claude.com — cache 60s, tenu a jour en arriere-plan)
STATUS_IND=$(cat "$STATUS_CACHE" 2>/dev/null) || STATUS_IND="none"
DOT="\xe2\x97\x8f"  # ●
case "$STATUS_IND" in
  none)        LINE1="${LINE1} $(printf '%b' "${BGREEN}${DOT}${RST}")" ;;
  minor)       LINE1="${LINE1} $(printf '%b' "${BYELLOW}${DOT}${RST}")" ;;
  major)       LINE1="${LINE1} $(printf '%b' "${ORANGE}${DOT}${RST}")" ;;
  critical)    LINE1="${LINE1} $(printf '%b' "${BRED}${DOT}${RST}")" ;;
  maintenance) LINE1="${LINE1} $(printf '%b' "${BLUE}${DOT}${RST}")" ;;
esac

# ============================================================================
# LIGNE 2 : Barre contexte | Cout session | Duree | Git
# ============================================================================

# --- Barre de progression ---
BAR_WIDTH=15
FILLED=$((CTX_PCT_INT * BAR_WIDTH / 100))
[ "$FILLED" -gt "$BAR_WIDTH" ] && FILLED=$BAR_WIDTH
EMPTY=$((BAR_WIDTH - FILLED))

if [ "$CTX_PCT_INT" -ge 90 ]; then
  BAR_COLOR="$BRED"
  PCT_LABEL="$(printf '%b' "${BOLD}${BRED}")${CTX_PCT_INT}%$(printf '%b' "${RST}")"
elif [ "$CTX_PCT_INT" -ge 70 ]; then
  BAR_COLOR="$BYELLOW"
  PCT_LABEL="$(printf '%b' "${BOLD}${BYELLOW}")${CTX_PCT_INT}%$(printf '%b' "${RST}")"
else
  BAR_COLOR="$BGREEN"
  PCT_LABEL="$(printf '%b' "${BGREEN}")${CTX_PCT_INT}%$(printf '%b' "${RST}")"
fi

BAR_FILLED=""
BAR_EMPTY=""
for ((i=0; i<FILLED; i++)); do BAR_FILLED+="█"; done
for ((i=0; i<EMPTY; i++)); do BAR_EMPTY+="░"; done

BAR_SEGMENT="$(printf '%b' "${BAR_COLOR}")${BAR_FILLED}$(printf '%b' "${DIM}${GRAY}")${BAR_EMPTY}$(printf '%b' "${RST}") ${PCT_LABEL}"

# --- Session : cout ---
COST_FMT=$(printf '$%.2f' "$COST" 2>/dev/null) || COST_FMT='$0.00'
SESSION_SEGMENT="$(printf '%b' "${YELLOW}")${COST_FMT}$(printf '%b' "${RST}")"

# --- Duree de session ---
DURATION_MS=${DURATION_MS%.*}
DURATION_SEC=$((DURATION_MS / 1000))
MINS=$((DURATION_SEC / 60))
SECS=$((DURATION_SEC % 60))
if [ "$MINS" -gt 0 ]; then
  DURATION_FMT="${MINS}m ${SECS}s"
else
  DURATION_FMT="${SECS}s"
fi
DURATION_SEGMENT="$(printf '%b' "${GRAY}")${DURATION_FMT}$(printf '%b' "${RST}")"

# Assemblage ligne 2
LINE2="${BAR_SEGMENT}$(printf '%b' "${SEP}")${SESSION_SEGMENT}$(printf '%b' "${SEP}")${DURATION_SEGMENT}${GIT_SEGMENT}"

# ============================================================================
# LIGNE 3 : Usage reel via API OAuth Anthropic (5h + 7j + Fable 7j)
# Source : /api/oauth/usage — donnees officielles du plan Max20
# Cache dans /tmp (TTL 300s), tenu a jour en arriere-plan : voir refresh_usage plus haut
# ============================================================================

# Le rendu ne lit que le cache. Sans cache (premier lancement, /tmp purge) : derniers
# pourcentages connus du fichier durable, les couts arrivent avec le premier rafraichissement.
USAGE_DATA=$(cat "$USAGE_CACHE" 2>/dev/null) || USAGE_DATA=""
if [ -z "$USAGE_DATA" ]; then
  USAGE_DATA=$(cat "$USAGE_SESSION_FILE" 2>/dev/null) || USAGE_DATA=""
  USAGE_DATA="${USAGE_DATA:-||0||}|0|0"
fi

# Parsing du cache (garantir 7 champs meme si cache ancien/incomplet)
IFS='|' read -r PCT_5H RESET_5H_ISO PCT_7D RESET_7D_ISO PCT_FABLE WEEK_COST BLOCK_COST <<< "$USAGE_DATA"
WEEK_COST="${WEEK_COST:-0}"
BLOCK_COST="${BLOCK_COST:-0}"
# Quota 5h : vide si l'API ne rapporte pas de fenetre 5h en cours (segment masque, comme Fable)
PCT_5H_INT=""
if [ -n "${PCT_5H:-}" ]; then
  PCT_5H_INT=$(printf '%.0f' "$PCT_5H" 2>/dev/null) || PCT_5H_INT=""
fi
PCT_7D_INT=$(printf '%.0f' "${PCT_7D:-0}" 2>/dev/null) || PCT_7D_INT=0
# Quota Fable : vide si le compte est sans limite dediee (segment masque)
PCT_FABLE_INT=""
if [ -n "${PCT_FABLE:-}" ]; then
  PCT_FABLE_INT=$(printf '%.0f' "$PCT_FABLE" 2>/dev/null) || PCT_FABLE_INT=""
fi

# --- Mini-barre ▰▱ (10 blocs) ---
mini_bar() {
  local pct=${1:-0} color=$2
  local filled=$((pct / 10))
  [ "$filled" -gt 10 ] && filled=10
  [ "$filled" -lt 0 ] && filled=0
  local empty=$((10 - filled))
  local bar_f="" bar_e=""
  for ((i=0; i<filled; i++)); do bar_f+="▰"; done
  for ((i=0; i<empty; i++)); do bar_e+="▱"; done
  printf '%b' "${color}${bar_f}${DIM}${GRAY}${bar_e}${RST}"
}

# --- Couleur selon seuil ---
usage_color() {
  local pct=$1
  if [ "$pct" -ge 90 ]; then printf '%b' "$BRED"
  elif [ "$pct" -ge 70 ]; then printf '%b' "$BYELLOW"
  else printf '%b' "$BGREEN"; fi
}

COLOR_5H=$(usage_color "${PCT_5H_INT:-0}")
COLOR_7D=$(usage_color "$PCT_7D_INT")

# --- Timer 5h ---
NOW_EPOCH=$(date +%s)
if [ -n "$RESET_5H_ISO" ]; then
  RESET_5H_EPOCH=$(date -d "$RESET_5H_ISO" +%s 2>/dev/null || echo 0)
  REMAIN_5H=$((RESET_5H_EPOCH - NOW_EPOCH))
  [ "$REMAIN_5H" -lt 0 ] && REMAIN_5H=0
else
  REMAIN_5H=0
fi

REMAIN_5H_H=$((REMAIN_5H / 3600))
REMAIN_5H_M=$(( (REMAIN_5H % 3600) / 60 ))
if [ "$REMAIN_5H" -gt 0 ]; then
  TIMER_5H="${REMAIN_5H_H}h${REMAIN_5H_M}m"
else
  TIMER_5H="--"
fi

# --- Timer 7j ---
if [ -n "$RESET_7D_ISO" ]; then
  RESET_7D_EPOCH=$(date -d "$RESET_7D_ISO" +%s 2>/dev/null || echo 0)
  REMAIN_7D=$((RESET_7D_EPOCH - NOW_EPOCH))
  [ "$REMAIN_7D" -lt 0 ] && REMAIN_7D=0
else
  REMAIN_7D=0
fi

REMAIN_7D_D=$((REMAIN_7D / 86400))
REMAIN_7D_H=$(( (REMAIN_7D % 86400) / 3600 ))
if [ "$REMAIN_7D_D" -gt 0 ]; then
  TIMER_7D="${REMAIN_7D_D}j ${REMAIN_7D_H}h"
elif [ "$REMAIN_7D" -gt 0 ]; then
  REMAIN_7D_M=$(( (REMAIN_7D % 3600) / 60 ))
  TIMER_7D="${REMAIN_7D_H}h ${REMAIN_7D_M}m"
else
  TIMER_7D="--"
fi

# Assemblage ligne 3
BAR_5H=$(mini_bar "${PCT_5H_INT:-0}" "$COLOR_5H")
BAR_7D=$(mini_bar "$PCT_7D_INT" "$COLOR_7D")

# --- Couts formates ---
WEEK_COST_FMT=$(printf '$%.2f' "${WEEK_COST:-0}" 2>/dev/null) || WEEK_COST_FMT='$0.00'
BLOCK_COST_FMT=$(printf '$%.2f' "${BLOCK_COST:-0}" 2>/dev/null) || BLOCK_COST_FMT='$0.00'

# --- Segment 5h : masque (separateur compris) tant que l'API ne rapporte pas de fenetre 5h ---
BLOCK_SEG=""
if [ -n "$PCT_5H_INT" ]; then
  BLOCK_SEG="$(printf '%b' "${WHITE}")5h$(printf '%b' "${RST}") ${BAR_5H} $(printf '%b' "${COLOR_5H}${BOLD}")${PCT_5H_INT}%$(printf '%b' "${RST}") $(printf '%b' "${DIM}${CYAN}")${TIMER_5H}$(printf '%b' "${RST}") $(printf '%b' "${BYELLOW}")${BLOCK_COST_FMT}$(printf '%b' "${RST}")$(printf '%b' "${SEP}")"
fi
WEEK_SEG="$(printf '%b' "${WHITE}")7j$(printf '%b' "${RST}") ${BAR_7D} $(printf '%b' "${COLOR_7D}${BOLD}")${PCT_7D_INT}%$(printf '%b' "${RST}") $(printf '%b' "${DIM}${CYAN}")${TIMER_7D}$(printf '%b' "${RST}") $(printf '%b' "${BYELLOW}")${WEEK_COST_FMT}$(printf '%b' "${RST}")"

# --- Segment Fable 7j : juste le pourcentage (limite hebdo dediee au modele) ---
FABLE_SEG=""
if [ -n "$PCT_FABLE_INT" ]; then
  COLOR_FABLE=$(usage_color "$PCT_FABLE_INT")
  FABLE_SEG="$(printf '%b' "${SEP}${GOLD}")Fable$(printf '%b' "${RST}") $(printf '%b' "${COLOR_FABLE}${BOLD}")${PCT_FABLE_INT}%$(printf '%b' "${RST}")"
fi

LINE3="${BLOCK_SEG}${WEEK_SEG}${FABLE_SEG}"

# Caches perimes : rafraichissement en arriere-plan, pris en compte au prochain rendu
lancer_rafraichissement

# ============================================================================
# SORTIE
# ============================================================================
printf '%b\n' "$LINE1"
printf '%b\n' "$LINE2"
printf '%b\n' "$LINE3"
