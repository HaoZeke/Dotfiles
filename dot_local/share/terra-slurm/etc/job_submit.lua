-- Server-side Slurm job_submit plugin for Terra (/etc/slurm-llnl/job_submit.lua).
-- Installed via apply-terra-slurm.sh / terra-5layer-root-setup.sh and enabled
-- with `JobSubmitPlugins=lua` in /etc/slurm-llnl/slurm.conf.
--
-- Design constraints:
--   * Zero subprocesses (slurmctld holds write locks while running this hook).
--   * Never mutates job_desc.name (rg-jobs keys history by SLURM_JOB_NAME).
--   * Never rejects normal work on edge cases; always returns slurm.SUCCESS.
--
-- Behaviour:
--   1. Resolves canonical project:<slug> from explicit comment, RG_PROJECT env,
--      work_dir, batch script text, or argv paths, plus ttr-/reader- family.
--   2. Stamps `project:<slug>` into job_desc.comment (preserving keep, etc.).
--   3. Serializes same-project submissions (both sbatch and srun) behind active
--      non-light jobs listed in /tmp/rg-jobs-active-projects.tsv (written
--      atomically by rg-jobs.service) when no explicit dependency or
--      allow-concurrent opt-out was given.
--   4. Emits a non-blocking advisory via slurm.log_user when a heavy job
--      submits from $HOME with no identifiable repository or project tag.

local ACTIVE_PROJECTS_DEFAULT = "/tmp/rg-jobs-active-projects.tsv"
local ACTIVE_PROJECTS_MAX_AGE = 15

local LIGHT_TOKENS = {
  "prose", "commits", "light", "look", "live", "signal",
  "probe", "shots", "publish", "lint", "fmt", "docs",
}

local GENERIC_SUBDIRS = {
  src = true, crates = true, tests = true, test = true, docs = true, doc = true,
  scripts = true, build = true, target = true, bin = true, lib = true, pkg = true,
  cmd = true, app = true, apps = true, packages = true, recipes = true,
  bench = true, examples = true, include = true, config = true,
}

local GENERIC_JOB_NAMES = {
  bash = true, sh = true, env = true, cargo = true, python = true, python3 = true,
  uv = true, make = true, ninja = true, cmake = true, wrap = true, timeout = true,
  time = true, nice = true, podman = true, node = true, npm = true, just = true,
  pixi = true, ["rg-job-peak"] = true, srun = true, interactive = true, allocation = true,
}

local function is_specific_job_name(name)
  if type(name) ~= "string" or name == "" then
    return false
  end
  return not GENERIC_JOB_NAMES[name:lower()]
end

local PATH_PREFIXES = { "[/~]", "%$HOME/", "%${HOME}/" }

local function safe_field(obj, key)
  local ok, val = pcall(function() return obj[key] end)
  if ok then
    return val
  end
  return nil
end

local function normalize_slug(raw)
  if type(raw) ~= "string" then
    return nil
  end
  local s = raw:gsub("%.git$", ""):gsub("[^A-Za-z0-9._-]+$", ""):lower()
  if s == "" or s == "." or s == ".." then
    return nil
  end
  if not s:match("^[a-z0-9][a-z0-9._-]*$") then
    return nil
  end
  return s
end

local function is_light_job(name)
  if type(name) ~= "string" or name == "" then
    return false
  end
  local wrapped = "-" .. name:lower() .. "-"
  for _, tok in ipairs(LIGHT_TOKENS) do
    if wrapped:find("-" .. tok .. "-", 1, true) then
      return true
    end
  end
  return false
end

local function extract_repo_from_text(text)
  if type(text) ~= "string" or text == "" then
    return nil
  end
  local slice = text
  if #slice > 8192 then
    slice = slice:sub(1, 8192)
  end
  for _, pfx in ipairs(PATH_PREFIXES) do
    -- ~/Git/Private/<repo> (1-level repo root)
    local priv = slice:match(pfx .. "Git/[Pp]rivate/([A-Za-z0-9._-]+)")
    if priv then
      local slug = normalize_slug(priv)
      if slug then return slug end
    end
    -- ~/Git/Gitlab/(SURF|Mine)/<repo> or ~/Git/Gitlab/<repo>
    local gl_cat = slice:match(pfx .. "Git/[Gg]itlab/[Ss][Uu][Rr][Ff]/([A-Za-z0-9._-]+)")
      or slice:match(pfx .. "Git/[Gg]itlab/[Mm]ine/([A-Za-z0-9._-]+)")
    if gl_cat then
      local slug = normalize_slug(gl_cat)
      if slug then return slug end
    end
    local gl = slice:match(pfx .. "Git/[Gg]itlab/([A-Za-z0-9._-]+)")
    if gl then
      local slug = normalize_slug(gl)
      if slug then return slug end
    end
    -- ~/Git/Github/<org>/<repo> or 1-level ~/Git/Github/<repo>(/<generic-subdir>)
    local gh1, gh2 = slice:match(pfx .. "Git/[Gg]ithub/([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)")
    if gh1 and gh2 then
      local pick = GENERIC_SUBDIRS[gh2:lower()] and gh1 or gh2
      local slug = normalize_slug(pick)
      if slug then return slug end
    end
    local gh_one = slice:match(pfx .. "Git/[Gg]ithub/([A-Za-z0-9._-]+)")
    if gh_one then
      local slug = normalize_slug(gh_one)
      if slug then return slug end
    end
    -- ~/wt/<repo>/<branch>
    local wt = slice:match(pfx .. "wt/([A-Za-z0-9._-]+)")
    if wt then
      local slug = normalize_slug(wt)
      if slug then return slug end
    end
  end
  return nil
end

local function read_env_var(env, name)
  if type(env) ~= "table" and type(env) ~= "userdata" then
    return nil
  end
  local ok, direct = pcall(function() return env[name] end)
  if ok and type(direct) == "string" and direct ~= "" then
    return direct
  end
  local ok_iter = pcall(function()
    for _, entry in pairs(env) do
      if type(entry) == "string" then
        local prefix = name .. "="
        if entry:sub(1, #prefix) == prefix then
          direct = entry:sub(#prefix + 1)
          return
        end
      end
    end
  end)
  if ok_iter and type(direct) == "string" and direct ~= "" then
    return direct
  end
  return nil
end

local function argv_to_text(job_desc)
  local argv = safe_field(job_desc, "argv")
  if type(argv) ~= "table" and type(argv) ~= "userdata" then
    return ""
  end
  local argc = safe_field(job_desc, "argc")
  local limit = 64
  if type(argc) == "number" and argc > 0 and argc < limit then
    limit = argc
  end
  local parts = {}
  pcall(function()
    for i = 0, limit do
      local v = argv[i]
      if type(v) == "string" and v ~= "" then
        parts[#parts + 1] = v
      end
    end
  end)
  return table.concat(parts, " ")
end

local function valid_slurm_uint(v)
  if type(v) ~= "number" or v <= 0 then
    return nil
  end
  if slurm.NO_VAL and v == slurm.NO_VAL then
    return nil
  end
  if slurm.NO_VAL64 and v == slurm.NO_VAL64 then
    return nil
  end
  if v >= 4294967290 then
    return nil
  end
  return v
end

local function is_bare_home(work_dir)
  if type(work_dir) ~= "string" then
    return false
  end
  return work_dir:match("^/home/[^/]+/?$") ~= nil
end

local function is_heavy_request(job_desc)
  local cpus = valid_slurm_uint(safe_field(job_desc, "cpus_per_task"))
    or valid_slurm_uint(safe_field(job_desc, "min_cpus"))
    or 1
  local mem_node = valid_slurm_uint(safe_field(job_desc, "min_mem_per_node"))
  local mem_cpu = valid_slurm_uint(safe_field(job_desc, "min_mem_per_cpu"))
  local mem_mb = mem_node or (mem_cpu and (mem_cpu * cpus)) or 0
  return cpus >= 4 or mem_mb >= 4096
end

local function valid_job_id_list(ids)
  if type(ids) ~= "string" or ids == "" then
    return false
  end
  if ids:sub(1, 1) == ":" or ids:sub(-1, -1) == ":" or ids:find("::", 1, true) then
    return false
  end
  for tok in ids:gmatch("[^:]+") do
    if not (tok:match("^%d+$") or tok:match("^%d+_%d+$")) then
      return false
    end
  end
  return true
end

local function read_active_projects(path, now_ts)
  local fh = io.open(path, "r")
  if not fh then
    return nil
  end
  local header = fh:read("*l")
  if not header then
    fh:close()
    return nil
  end
  local ts = tonumber(header:match("^#%s*ts=(%d+)"))
  if not ts or (now_ts - ts) > ACTIVE_PROJECTS_MAX_AGE or (ts - now_ts) > ACTIVE_PROJECTS_MAX_AGE then
    fh:close()
    return nil
  end
  local active = {}
  for line in fh:lines() do
    local slug, ids = line:match("^([A-Za-z0-9._-]+)\t([0-9_:]+)$")
    if slug and valid_job_id_list(ids) then
      active[slug:lower()] = ids
    end
  end
  fh:close()
  return active
end

local function resolve_project(job_desc)
  local comment = safe_field(job_desc, "comment") or ""
  local script = safe_field(job_desc, "script")
  -- Slurm's job_submit/lua logs a warning in slurmctld whenever
  -- job_desc.environment is touched on a non-batch (srun/salloc) request.
  local env = nil
  if type(script) == "string" and script ~= "" then
    env = safe_field(job_desc, "environment")
  end
  local opt_out = false

  if type(comment) == "string" and comment:lower():find("allow-concurrent", 1, true) then
    opt_out = true
  end
  if env and read_env_var(env, "RG_SLURM_ALLOW_CONCURRENT") == "1" then
    opt_out = true
  end

  local slug = nil
  if type(comment) == "string" then
    local explicit = comment:match("project:([A-Za-z0-9._-]+)")
    if explicit then
      slug = normalize_slug(explicit)
    end
  end

  if not slug and env then
    local env_proj = read_env_var(env, "RG_PROJECT")
    if env_proj then
      slug = normalize_slug(env_proj)
    end
  end

  if not slug then
    slug = extract_repo_from_text(safe_field(job_desc, "work_dir"))
  end
  if not slug then
    slug = extract_repo_from_text(script)
  end
  if not slug then
    slug = extract_repo_from_text(argv_to_text(job_desc))
  end

  if not slug then
    local name = safe_field(job_desc, "name")
    if type(name) == "string" then
      local lower = name:lower()
      if lower:match("^ttr%-") or lower:match("^reader%-") then
        slug = "ttr-reader"
      end
    end
  end

  return slug, opt_out
end

function slurm_job_submit(job_desc, part_list, submit_uid)
  local ok, err = pcall(function()
    local name = safe_field(job_desc, "name") or ""
    local comment = safe_field(job_desc, "comment") or ""
    local work_dir = safe_field(job_desc, "work_dir") or ""
    local dep = safe_field(job_desc, "dependency")
    local light = is_light_job(name)
    local slug, opt_out = resolve_project(job_desc)

    if slug then
      local tag = "project:" .. slug
      if type(comment) ~= "string" or not comment:lower():find("project:", 1, true) then
        if type(comment) == "string" and comment ~= "" then
          job_desc.comment = comment .. " " .. tag
        else
          job_desc.comment = tag
        end
      end
    elseif (not opt_out) and (not light) and is_bare_home(work_dir) and is_heavy_request(job_desc) then
      if slurm.log_user then
        slurm.log_user(
          "terra job_submit: heavy job from $HOME without identifiable repo; pass -D <repo> or --comment=project:<slug> so per-project serialization applies"
        )
      end
    end

    if slug and (not opt_out) and (not light) and (dep == nil or dep == "") then
      local table_path = os.getenv("RG_SLURM_ACTIVE_PROJECTS_FILE") or ACTIVE_PROJECTS_DEFAULT
      local now_ts = tonumber(os.getenv("RG_SLURM_NOW")) or os.time()
      local active = read_active_projects(table_path, now_ts)
      local array_inx = safe_field(job_desc, "array_inx")
      local is_array = type(array_inx) == "string" and array_inx ~= ""
      local dep_parts = {}
      local active_ids = active and active[slug] or nil
      if active_ids then
        dep_parts[#dep_parts + 1] = "afterany:" .. active_ids
      end
      -- Synchronous zero-race barrier inside slurmctld for non-array,
      -- project-specific job names (independent of active-projects.tsv poll lag).
      if (not is_array) and is_specific_job_name(name) then
        dep_parts[#dep_parts + 1] = "singleton"
      end
      if #dep_parts > 0 then
        job_desc.dependency = table.concat(dep_parts, ",")
        if active_ids and slurm.log_user then
          slurm.log_user(
            "terra job_submit: serializing project:" .. slug .. " behind active job(s) " .. active_ids
              .. " (pass --comment=allow-concurrent to opt out)"
          )
        end
      end
    end
  end)

  if not ok and slurm.log_error then
    slurm.log_error("terra job_submit.lua non-fatal error: %s", tostring(err))
  end
  return slurm.SUCCESS
end

function slurm_job_modify(job_desc, job_rec, part_list, modify_uid)
  return slurm.SUCCESS
end

return slurm.SUCCESS
