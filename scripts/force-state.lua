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

local util   = require("util")
local top    = require("lib/graph/consistent-sort")
local gutils = require("lib/graph/graph-utils")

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

--- Drop every cached graph overlay so they are rebuilt from the base graph the
--- next time they are asked for. Call whenever storage.graph is replaced.
function force_state.invalidate_graphs()
    for _, state in pairs(storage.force_state or {}) do
        state.tech_graph             = nil
        state.tech_sort_info         = nil
        state.science_pack_graph     = nil
        state.science_pack_name      = nil
        state.science_pack_crafted   = nil
        state.science_pack_sort_info = nil
    end
end

--- Forget a force that no longer exists. on_forces_merged destroys the source
--- force, and without this its state would sit in the save forever.
function force_state.forget(force_name)
    if storage.force_state then storage.force_state[force_name] = nil end
end

-- ─── Tech graph ───────────────────────────────────────────────────────

-- The base graph with every technology this force has NOT researched wired to
-- the "false" node, so the panel can colour by what this force can reach now.
local function build_tech_graph(force)
    local tech_graph = util.table.deepcopy(storage.graph)
    for _, node in pairs(tech_graph.nodes) do
        if node.type == "technology" then
            local tech = force.technologies[node.name]
            if not (tech and tech.researched) then
                gutils.add_edge(tech_graph, gutils.key("false", ""), node)
            end
        end
    end
    return tech_graph
end

--- Built on first use rather than for every force at init: a deep copy of the
--- graph per force is not cheap, and most forces never open the panel.
function force_state.tech_sort_info(force)
    local state = force_state.get(force)
    if not state.tech_sort_info then
        state.tech_graph     = build_tech_graph(force)
        state.tech_sort_info = top.sort(state.tech_graph)
    end
    return state.tech_sort_info
end

--- Move one technology from "false" to "true" in this force's graph.
function force_state.on_technology_researched(force, research)
    local state = force_state.get(force)

    -- Nothing to patch if this force has never opened the panel; the graph reads
    -- its real research when it is eventually built.
    if not state.tech_graph then return end

    local tech_graph = state.tech_graph
    local node_key = gutils.key("technology", research.name)
    local node = tech_graph.nodes[node_key]
    local remove_edge_key = gutils.ekey({start = gutils.key("false", ""), stop = node_key})
    if tech_graph.edges[remove_edge_key] ~= nil then
        gutils.remove_edge(tech_graph, remove_edge_key)
        local new_edge = gutils.add_edge(tech_graph, gutils.key("true", ""), node)
        state.tech_sort_info = top.sort(tech_graph, state.tech_sort_info,
            {tech_graph.nodes[new_edge.start], tech_graph.nodes[new_edge.stop]})
    end
end

-- ─── Science pack graph ───────────────────────────────────────────────

local function is_science_pack(graph, node)
    for _, depnode in pairs(gutils.depnodes(graph, node)) do
        if depnode.type == "science-pack-set-science" then return true end
    end
    return false
end

--- Which of `names` this force has ever produced. Surfaces are the outer loop so
--- each one's statistics are fetched once, not once per science pack.
local function produced_by(force, names)
    local produced = {}
    for _, surface in pairs(game.surfaces) do
        local stats = force.get_item_production_statistics(surface)
        for name in pairs(names) do
            if not produced[name] and stats.get_input_count(name) > 0 then
                produced[name] = true
            end
        end
    end
    return produced
end

-- The base graph with the prerequisites of every science pack this force has not
-- yet made cut away, so those packs read as out of reach.
local function build_science_pack_graph(force)
    local graph = util.table.deepcopy(storage.graph)

    local packs = {}
    for _, node in pairs(graph.nodes) do
        if node.type == "item" and is_science_pack(graph, node) then
            packs[node.name] = node
        end
    end

    local names = {}
    for name in pairs(packs) do names[name] = true end
    local crafted = produced_by(force, names)

    local tracked = {}
    for name, node in pairs(packs) do
        if not crafted[name] then
            tracked[name] = true
            local edges_to_remove = {}
            for pre in pairs(node.pre) do
                table.insert(edges_to_remove, pre)
            end
            for _, pre in pairs(edges_to_remove) do
                gutils.remove_edge(graph, pre)
            end
        end
    end

    return graph, tracked, crafted
end

function force_state.science_pack_sort_info(force)
    local state = force_state.get(force)
    if not state.science_pack_sort_info then
        local graph, tracked, crafted = build_science_pack_graph(force)
        state.science_pack_graph     = graph
        state.science_pack_name      = tracked
        state.science_pack_crafted   = crafted
        state.science_pack_sort_info = top.sort(graph)
    end
    return state.science_pack_sort_info
end

--- Wire up any science pack this force has made since the graph was built.
---
--- This used to run from an on_nth_tick(10) sweep over every surface, for one
--- force, whether or not anyone was looking. Doing it when the panel opens is the
--- same work at the only moment the answer is read.
function force_state.refresh_science_packs(force)
    local state = force_state.get(force)
    if not state.science_pack_graph then return end

    local pending = {}
    for name in pairs(state.science_pack_name) do
        if not state.science_pack_crafted[name] then pending[name] = true end
    end
    if not next(pending) then return end

    local graph = state.science_pack_graph
    for name in pairs(produced_by(force, pending)) do
        state.science_pack_crafted[name] = true
        local new_edge = gutils.add_edge(graph, gutils.key("true", ""), gutils.key("item", name))
        state.science_pack_sort_info = top.sort(graph, state.science_pack_sort_info,
            {graph.nodes[new_edge.start], graph.nodes[new_edge.stop]})
    end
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

    -- Graph overlays are rebuilt per force on demand; the global copies are dead.
    storage.tech_graph             = nil
    storage.tech_sort_info         = nil
    storage.science_pack_graph     = nil
    storage.science_pack_name      = nil
    storage.science_pack_crafted   = nil
    storage.science_pack_sort_info = nil
end

return force_state
