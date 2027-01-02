#!/usr/bin/env bash
# Regenerates the TCK catalog (every operation of the Docker Engine API) from moby's swagger.
# Usage: scripts/tck-catalog.sh [moby tag, default v28.5.2 = API v1.51]
set -euo pipefail

TAG=${1:-v28.5.2}
OUT="$(git rev-parse --show-toplevel)/tck/docker-api.json"

curl -fsSL "https://raw.githubusercontent.com/moby/moby/${TAG}/api/swagger.yaml" | ruby -ryaml -rjson -e '
  # Tags of the API that cannot apply to socktainer: there is no Swarm and no plugin system.
  NA = {
    "Swarm" => "swarm", "Node" => "swarm", "Service" => "swarm", "Task" => "swarm",
    "Secret" => "swarm", "Config" => "swarm", "Plugin" => "plugins", "Session" => "buildkit session",
  }
  # Parameters and filter keys that cannot apply either, by endpoint ("*" = everywhere).
  NA_PARAMS = {
    "*" => {
      "is-task" => "swarm", "isolation" => "Windows only", "scope" => "swarm", "node" => "swarm",
      "secret" => "swarm", "service" => "swarm", "config" => "swarm", "plugin" => "plugins",
      "daemon" => "no daemon events", "link" => "legacy links",
    },
    "GET /networks/{id}" => { "verbose" => "swarm" },
    # Exercising these on a real engine prunes or removes what belongs to the user.
    "POST /build/prune" => %w[type inuse shared private]
      .to_h { |name| [name, "selects real cache records: not testable without pruning the user build cache"] },
    "DELETE /images/{name}" => { "platforms" => "removes content other images share" },
    "POST /build" => %w[cpuperiod cpuquota cpusetcpus cpushares memory memswap shmsize squash rm forcerm]
      .to_h { |name| [name, "classic builder only"] }.merge("outputs" => "needs a BuildKit session"),
  }
  # Documented status codes no check can expect, with the reason. "dockerd: …" is what a real
  # engine (29.5) answers instead of the documented code.
  NA_STATUSES = {
    "POST /auth" => { "200" => "needs real credentials, which the TCK never stores", "204" => "needs real credentials" },
    "POST /networks/create" => { "403" => "predefined networks only", "404" => "dockerd: searches for a driver plugin at length" },
    "POST /networks/{id}/connect" => { "403" => "predefined and swarm networks only" },
    "POST /networks/{id}/disconnect" => { "403" => "predefined and swarm networks only" },
    "POST /images/{name}/push" => { "404" => "dockerd: 200, the error is in the stream" },
    "POST /images/{name}/tag" => { "409" => "dockerd: 201, a tag is moved" },
    "POST /images/create" => { "404" => "depends on what the registry answers" },
    "PUT /containers/{id}/archive" => { "403" => "dockerd: 400 for a read-only root filesystem" },
    "DELETE /containers/{id}" => { "400" => "dockerd: accepts any parameter value" },
    "GET /containers/{id}/attach/ws" => { "200" => "a WebSocket attach upgrades (101) or fails" },
  }
  doc = YAML.safe_load(STDIN.read, aliases: true)
  ops = doc["paths"].flat_map do |path, methods|
    methods.select { |m, _| %w[get post put delete head].include?(m) }.map do |method, op|
      tag = (op["tags"] || ["System"]).first
      entry = { "method" => method.upcase, "path" => path, "tag" => tag, "summary" => op["summary"] }
      entry["na"] = NA[tag] if NA[tag]
      entry["na"] = "swarm" if [method, path] == ["put", "/volumes/{name}"] # cluster volumes only
      na = NA_PARAMS["*"].merge(NA_PARAMS["#{method.upcase} #{path}"] || {})
      params = (op["parameters"] || []).select { |p| p["in"] == "query" }
      query = params.map { |p| p["name"] }
      # The filters parameter documents its keys as a list: - `key=<value>` ...
      filters = params.select { |p| p["name"] == "filters" }
        .flat_map { |p| (p["description"] || "").scan(/^\s*-\s+`([a-z-]+)[=`]/).flatten }.uniq
      entry["query"] = query - na.keys
      entry["filters"] = filters - na.keys
      entry["naParams"] = (query + filters) & na.keys
      na_statuses = NA_STATUSES["#{method.upcase} #{path}"] || {}
      entry["statuses"] = op["responses"].keys.map(&:to_s) - ["500"] - na_statuses.keys
      entry["naStatuses"] = na_statuses unless na_statuses.empty?
      entry
    end
  end
  puts JSON.pretty_generate({ "apiVersion" => doc["info"]["version"], "endpoints" => ops })
' > "$OUT"

echo "Wrote $(grep -c '"method"' "$OUT") endpoints to $OUT"
