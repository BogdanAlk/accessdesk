#!/usr/bin/env bash
# Быстрая проверка: не утекли ли секреты в рабочее дерево/индекс Git.
# Ищет типичные маркеры (Telegram bot token, приватные ключи, присвоенные
# пароли) и файлы, которых не должно быть в индексе (.env, *.tfstate, ключи,
# kubeconfig, сертификаты). Это эвристика, НЕ полноценный сканер: полную
# историю проверяйте gitleaks / trufflehog (см. примечание внизу).
#
# Использование:  bash scripts/secret-check.sh
# Код возврата 1, если найдено что-то НЕ из белого списка (удобно для гейта).

set -u
cd "$(dirname "$0")/.."

# Известные учебные значения-заглушки (не секреты, лаборатория):
#   accessdesk — пароль локального compose-стека/БД data-01,
#   zabbix     — пароль БД самого Zabbix (только внутри docker-сети).
ALLOW='accessdesk|zabbix'

RC=0

echo "=== 1. Файлы в индексе, похожие на секреты ==="
# Регулярки (E), а не глобы: иначе в grep попадают '*' и '.' как метасимволы.
PATTERNS=(
  '(^|/)\.env(\.|$)'
  '\.pem$'
  '_key\.'
  '(^|/)id_rsa'
  '(^|/)id_ed25519'
  'kubeconfig'
  '\.tfstate(\.|$)'
  '\.tfvars$'
  '(^|/)credentials'
  '\.pfx$'
  '\.p12$'
  '\.key$'
)
FOUND=0
# Одна регулярка-альтернатива: grep -E принимает несколько шаблонов только
# через -e (иначе второй и далее считаются именами файлов).
FILE_RE="$(IFS='|'; echo "${PATTERNS[*]}")"
while IFS= read -r f; do
  [ -n "$f" ] && { echo "  [FAIL] $f"; FOUND=1; RC=1; }
done < <(git ls-files | grep -E -- "$FILE_RE" | grep -Ev '(\.pub|\.crt|\.example|\.gitignore)$' | grep -Ev '^docs/(security|demos)/' || true)
[ "$FOUND" = 0 ] && echo "  ok: подозрительных файлов в индексе нет"

echo
echo "=== 2. Подозрительные строки в отслеживаемых файлах ==="

# Telegram bot token: <digits>:AA<35 chars>
PAT_TG='[0-9]{8,12}:AA[A-Za-z0-9_-]{30,40}'
# Приватные ключи
PAT_KEY='-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----'
# Пароль переменной в явном виде: значение не начинается с $ (ссылка на env),
# не placeholder в угловых скобках и не из белого списка учебных значений.
PAT_PASS='(^|[^A-Za-z0-9_])(SMTP_PASSWORD|ZABBIX_PASSWORD|TELEGRAM_BOT_TOKEN|NEXUS_PASS|POSTGRES_PASSWORD)[[:space:]]*[:=][[:space:]]*["'"'"']?[A-Za-z0-9_./@!#%^&*+-]{6,}'

HITS=0
scan() {   # scan <regex> <skip_docs_flag>
  local re=$1 skip_docs=${2:-0} line val
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    case "$line" in *=*) : ;; esac
    # отрезаем «filename:line:» для проверки значения
    val=${line#*:*:}
    # белый список: значение после =/: — слово accessdesk или zabbix
    if printf '%s\n' "$val" | grep -Eq "[:=][[:space:]]*[\"']?($ALLOW)[\"']?[[:space:]]*$"; then
      echo "  [allow] $line"
      continue
    fi
    echo "  [HIT]   $line"
    HITS=1
  done < <(if [ "$skip_docs" = 1 ]; then
             git grep -nEI -- "$re" -- . ':!docs/*' ':!scripts/secret-check.sh' 2>/dev/null || true
           else
             git grep -nEI -- "$re" -- . ':!scripts/secret-check.sh' 2>/dev/null || true
           fi)
}

scan "$PAT_TG" 1
scan "$PAT_KEY" 1
scan "$PAT_PASS" 1
echo "  (docs/ исключены из построчной проверки: там только имена переменных и примеры команд)"
[ "$HITS" = 0 ] && echo "  ok: секретных строк не найдено" || RC=1

echo
echo "=== 3. Незакоммиченные файлы (взгляд) ==="
git status --short | sed 's/^/  /'

echo
echo "=== 4. Как устроено хранение секретов ==="
echo "  Пароли, токены, kubeconfig — только в переменных окружения / Kubernetes Secret / ~/.kube,"
echo "  не в файлах репозитория. Исключение: учебные заглушки accessdesk и zabbix (см. ALLOW выше)."
echo "  Полная проверка истории (если когда-то секрет попал в коммит):"
echo "     docker run --rm -v \"\$PWD:/repo\" zricethezav/gitleaks:latest detect -s /repo"

exit $RC
