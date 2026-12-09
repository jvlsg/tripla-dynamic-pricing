#!/usr/bin/env bash
# Mark three Combinations as just queried and leave one cold.
# Watch interview-cron for about two minutes. Local-fast refreshes every minute.
# The stack is already up with local-fast and the observability profile.
set -euo pipefail
cd "$(dirname "$0")/../.."

hot=(
  "Summer|GitawayHotel|SingletonRoom"
  "Autumn|GitawayHotel|SingletonRoom"
  "Winter|GitawayHotel|BooleanTwin"
)

echo "Relevant set (hot) and the combination the sweep should leave alone (cold):"
docker compose exec -T -e RAILS_LOG_LEVEL=error interview-dev ./bin/rails runner '
  Combination.update_all(last_queried_at: nil)
  {
    "hot" => [
      %w[Summer GitawayHotel SingletonRoom],
      %w[Autumn GitawayHotel SingletonRoom],
      %w[Winter GitawayHotel BooleanTwin]
    ],
    "cold" => [
      %w[Spring RecursionRetreat RestfulKing]
    ]
  }.each do |role, rows|
    rows.each do |period, hotel, room|
      combination = Combination.find_by!(period: period, hotel: hotel, room: room)
      puts "#{role} combination_id=#{combination.id} #{period} #{hotel} #{room}"
    end
  end
'

echo
echo "Querying the hot combinations so the next sweep includes them."
for triple in "${hot[@]}"; do
  IFS='|' read -r period hotel room <<<"$triple"
  echo
  echo "-- ${period} / ${hotel} / ${room}"
  curl -sS --connect-timeout 2 --max-time 15 -w '\nHTTP %{http_code}\n' \
    "http://localhost:3000/api/v1/pricing?period=${period}&hotel=${hotel}&room=${room}" || true
done

cat <<'EOF'

Watch interview-cron for about two minutes. The hot combination ids should show up
on the sweep. The cold one should stay out of it. rate-api has to answer for new
Calculations to be stored.
  docker compose logs -f interview-cron
  http://localhost:8081
EOF
