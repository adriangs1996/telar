-- telar's own flags of a review: predicates over one file of a change set, merged with the ones
-- the configuration names under `runtime.review.flags`, and its selected profile's. A flag only
-- orders the review lens and shows as a chip; it never blocks anything. docs/configuration.md,
-- "Review flags", describes the file a predicate gets.

local function any(lines, patterns)
  for _, line in ipairs(lines) do
    for _, pattern in ipairs(patterns) do
      if line:find(pattern) then
        return true
      end
    end
  end

  return false
end

local function name_of(path)
  return path:match("[^/]*$")
end

-- Added lines that skip a test, or disable one, in the frameworks most projects use.
local skips = {
  "%f[%w_]it%.skip%f[^%w_]",
  "%f[%w_]describe%.skip%f[^%w_]",
  "%f[%w_]test%.skip%f[^%w_]",
  "%f[%w_]it%.only%f[^%w_]",
  "%f[%w_]describe%.only%f[^%w_]",
  "%f[%w_]test%.only%f[^%w_]",
  "%f[%w_]xit%s*[%(\"']",
  "%f[%w_]xdescribe%s*[%(\"']",
  "%f[%w_]xtest%s*[%(\"']",
  "@pytest%.mark%.skip",
  "@pytest%.mark%.xfail",
  "@unittest%.skip",
  "%f[%w_]pytest%.skip%(",
  "#%[ignore",
  "DISABLED_",
  "GTEST_SKIP",
  "@Disabled%f[^%w_]",
  "@Ignore%f[^%w_]",
  "%f[%w_]t%.Skip%(",
}

local ci = {
  "^%.github/workflows/",
  "^%.github/actions/",
  "^%.gitlab%-ci%.ya?ml$",
  "^%.gitlab/ci/",
  "^%.circleci/",
  "^%.buildkite/",
  "^%.travis%.ya?ml$",
  "^%.drone%.ya?ml$",
  "^%.woodpecker",
  "^azure%-pipelines%.ya?ml$",
  "^bitbucket%-pipelines%.ya?ml$",
  "^appveyor%.ya?ml$",
  "^Jenkinsfile$",
}

local manifests = {
  ["package.json"] = true,
  ["package-lock.json"] = true,
  ["npm-shrinkwrap.json"] = true,
  ["yarn.lock"] = true,
  ["pnpm-lock.yaml"] = true,
  ["bun.lock"] = true,
  ["bun.lockb"] = true,
  ["deno.json"] = true,
  ["deno.lock"] = true,
  ["Cargo.toml"] = true,
  ["Cargo.lock"] = true,
  ["go.mod"] = true,
  ["go.sum"] = true,
  ["Gemfile"] = true,
  ["Gemfile.lock"] = true,
  ["pyproject.toml"] = true,
  ["poetry.lock"] = true,
  ["uv.lock"] = true,
  ["Pipfile"] = true,
  ["Pipfile.lock"] = true,
  ["setup.py"] = true,
  ["setup.cfg"] = true,
  ["composer.json"] = true,
  ["composer.lock"] = true,
  ["pom.xml"] = true,
  ["build.gradle"] = true,
  ["build.gradle.kts"] = true,
  ["settings.gradle"] = true,
  ["settings.gradle.kts"] = true,
  ["gradle.lockfile"] = true,
  ["Package.swift"] = true,
  ["Package.resolved"] = true,
  ["Podfile"] = true,
  ["Podfile.lock"] = true,
  ["mix.exs"] = true,
  ["mix.lock"] = true,
  ["vcpkg.json"] = true,
  ["conanfile.txt"] = true,
  ["conanfile.py"] = true,
  ["flake.nix"] = true,
  ["flake.lock"] = true,
  ["packages.config"] = true,
  ["Directory.Packages.props"] = true,
}

-- What a CMake file says when it brings in a dependency.
local cmake_dependencies = { "FetchContent_Declare", "ExternalProject_Add", "CPMAddPackage", "find_package" }

local defaults = {
  -- A test file deleted, or a test skipped or disabled in the lines added.
  test_removed = function(file)
    return (file.group == "tests" and file.status == "deleted") or any(file.added, skips)
  end,

  ci = function(file)
    for _, pattern in ipairs(ci) do
      if file.path:find(pattern) then
        return true
      end
    end

    return false
  end,

  dependencies = function(file)
    local name = name_of(file.path)
    if manifests[name] or name:find("^requirements.*%.txt$") or name:find("%.gemspec$") or name:find("%.csproj$") then
      return true
    end

    local cmake = name == "CMakeLists.txt" or name:find("%.cmake$")
    return cmake and (any(file.added, cmake_dependencies) or any(file.removed, cmake_dependencies)) or false
  end,

  mode = function(file)
    return file.old_mode ~= "" and file.new_mode ~= "" and file.old_mode ~= file.new_mode
  end,

  -- telar's own scanner, the one that keeps keys out of the history, found a token or a private
  -- key in an added line.
  secret = function(file)
    return file.secrets > 0
  end,
}

local most_flags = 16
local longest_name = 32

-- The flags in force: telar's, then the configuration's over them, then its profile's; a name set
-- to false is turned off. Their names, sorted, and what runs one of them over a file.
return function(config, profile)
  local active = {}
  for name, predicate in pairs(defaults) do
    active[name] = predicate
  end

  local function layer(runtime)
    local review = type(runtime) == "table" and runtime.review
    local flags = type(review) == "table" and review.flags
    if type(flags) ~= "table" then
      return
    end

    for name, predicate in pairs(flags) do
      if predicate == false then
        active[name] = nil
      elseif type(predicate) == "function" then
        active[name] = predicate
      end
    end
  end

  if type(config) == "table" then
    layer(config.runtime)
    local profiles = config.profiles
    local selected = profile ~= "" and type(profiles) == "table" and profiles[profile]
    if type(selected) == "table" then
      layer(selected.runtime)
    end
  end

  local names = {}
  for name in pairs(active) do
    if type(name) == "string" and #name <= longest_name and name:find("^[%w_%-]+$") then
      names[#names + 1] = name
    end
  end

  table.sort(names)
  while #names > most_flags do
    names[#names] = nil
  end

  -- Whether flag `name` raises on `file`: true, or nothing.
  return names, function(name, file)
    if active[name](file) then
      return true
    end
  end
end
