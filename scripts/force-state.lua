-- Everything the randomizer writes onto a LuaForce, plus the state it keeps per
-- force, in one place.
--
-- WHY THIS FILE EXISTS
--
-- Setting a force property once in on_init, or keeping one counter in storage,
-- is correct on a normal map: there is one player force, it exists before the
-- first tick, and it is never reset, so "the map's progress" and "the player's
-- progress" are the same thing. Two kinds of map break that:
--
--   * Multi-force scenarios (Multi-Team Support, Team Starts, Biter Battles)
--     create forces during play. A force born after on_init never got the
--     property at all.
--
--   * Those same scenarios reuse forces. LuaForce.reset() restores every
--     technology, recipe and force flag to its prototype default, so anything
--     we wrote is silently undone. reset_technology_effects() does the same to
--     recipe availability while leaving research alone.
--
-- So instead of writing force properties at one point in time, collect them in
-- reapply() and call it from every point where a force can need them:
--
--   on_init                       forces that already exist
--   on_force_created              forces born later
--   on_force_reset                forces restored to defaults
--   on_technology_effects_reset   recipe availability re-derived
--
-- setup() is reapply() plus a fresh state table, for the two cases where the
-- force is starting over rather than being topped up.
--
-- On a single-force map only on_init ever fires, and the per-force tables have
-- exactly one entry, so the behaviour is identical to the globals this replaced.

local force_state = {}

local STARTING_DERANDOMIZATIONS = 2
local TECHS_PER_DERANDOMIZATION = 10

-- Recipe name for a derandomization, from the key we store it under.
local function derandomized_recipe_name(key)
    return "derandomized-" .. key
end

-- ─── Storage ──────────────────────────────────────────────────────────

--- The state table for one force, created on demand so a force we have never
--- seen (mod added mid-game, force created before this version) still works.
function force_state.get(force)
    storage.force_state = storage.force_state or {}
    local state = storage.force_state[force.name]
    if state == nil then
        state = {
            num_derandomizations        = STARTING_DERANDOMIZATIONS,
            techs_until_derandomization = TECHS_PER_DERANDOMIZATION,
            already_derandomized        = {},
        }
        storage.force_state[force.name] = state
    end
    return state
end

--- Apply every force property the randomizer owns. Must be idempotent: it runs
--- again every time the engine hands a force back to us in a default state.
function force_state.reapply(force)
    -- Give ability to mine fluid immediately to make things easier
    force.mining_with_fluid = true

    -- Recipes the force bought with a derandomization. A technology-effects
    -- reset turns these back off without touching the research that paid.
    for key in pairs(force_state.get(force).already_derandomized) do
        local recipe = force.recipes[derandomized_recipe_name(key)]
        if recipe then recipe.enabled = true end
    end
end

function force_state.reapply_all()
    for _, force in pairs(game.forces) do
        force_state.reapply(force)
    end
end

--- Give a force a clean slate. Used for forces new to us and for forces the
--- engine has just reset: their research is gone, so what it earned goes too.
function force_state.setup(force)
    storage.force_state = storage.force_state or {}
    storage.force_state[force.name] = nil
    force_state.reapply(force)
end

function force_state.setup_all()
    for _, force in pairs(game.forces) do
        force_state.setup(force)
    end
end

--- Forget a force that no longer exists. on_forces_merged destroys the source
--- force, and without this its state would sit in the save forever.
function force_state.forget(force_name)
    if storage.force_state then storage.force_state[force_name] = nil end
end

-- ─── Derandomizations ─────────────────────────────────────────────────

function force_state.derandomizations_left(force)
    return force_state.get(force).num_derandomizations
end

function force_state.techs_until_derandomization(force)
    return force_state.get(force).techs_until_derandomization
end

function force_state.is_derandomized(force, key)
    return force_state.get(force).already_derandomized[key] == true
end

--- Credit the researching force towards its next derandomization.
function force_state.on_research_finished(force)
    local state = force_state.get(force)
    state.techs_until_derandomization = state.techs_until_derandomization - 1
    if state.techs_until_derandomization == 0 then
        state.techs_until_derandomization = TECHS_PER_DERANDOMIZATION
        state.num_derandomizations = state.num_derandomizations + 1
    end
end

--- Spend one derandomization and unlock the recipe on this force. Returns false
--- when the force has none left, or the recipe does not exist.
function force_state.derandomize(force, key)
    local state = force_state.get(force)
    if state.num_derandomizations <= 0 then return false end

    local recipe = force.recipes[derandomized_recipe_name(key)]
    if not recipe then return false end

    state.num_derandomizations = state.num_derandomizations - 1
    state.already_derandomized[key] = true
    recipe.enabled = true
    return true
end

-- ─── Migration ────────────────────────────────────────────────────────

--- Move a save's single global budget onto the force that was using it, so runs
--- in progress keep their derandomizations.
function force_state.migrate()
    if storage.num_derandomizations ~= nil then
        local state = force_state.get(game.forces.player)
        state.num_derandomizations        = storage.num_derandomizations
        state.techs_until_derandomization = storage.techs_until_derandomization
                                            or TECHS_PER_DERANDOMIZATION
        state.already_derandomized        = storage.already_derandomized or {}
    end

    storage.num_derandomizations        = nil
    storage.techs_until_derandomization = nil
    storage.already_derandomized        = nil
end

return force_state
