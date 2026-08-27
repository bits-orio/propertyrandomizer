-- Everything the randomizer writes onto a LuaForce, in one place.
--
-- WHY THIS FILE EXISTS
--
-- Setting a force property once in on_init is correct on a normal map, where
-- every force exists before the first tick and is never reset. Two kinds of map
-- break that:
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
-- On a single-force map only the first of those ever fires, and the behaviour is
-- identical to the assignment this replaced.

local force_state = {}

--- Apply every force property the randomizer owns. Must be idempotent: it runs
--- again every time the engine hands a force back to us in a default state.
function force_state.reapply(force)
    -- Give ability to mine fluid immediately to make things easier
    force.mining_with_fluid = true
end

function force_state.reapply_all()
    for _, force in pairs(game.forces) do
        force_state.reapply(force)
    end
end

return force_state
