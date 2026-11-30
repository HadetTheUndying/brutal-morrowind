#ifndef OPENMW_MWMECHANICS_BRUTALSTAMINA_H
#define OPENMW_MWMECHANICS_BRUTALSTAMINA_H

#include <algorithm>

namespace MWMechanics::BrutalStamina
{
    constexpr double RecoveryDelay = .35;
    constexpr double SeriesWindow = 1.5;
    constexpr float ExhaustionReserve = .15f;
    constexpr float ExhaustedDamageMultiplier = .25f;

    // Runtime only: an interrupted action or a saved game never owns an attack queue.
    struct State
    {
        double mRecoveryUntil = 0.;
        double mLastBlockedFastAt = -1e9;
        double mLastMeleeAt = -1e9;
        int mBlockedFastSeries = 0;
        bool mExhausted = false;
        bool mGuardCostPaid = false; // Reset for each independent native melee stroke.
        bool mExhaustedStrike = false; // Snapshot before this stroke spends fatigue; shared by sweep contacts.
    };

    inline bool exhausted(const State& state, float current, float maximum)
    {
        return current <= 0.f || (state.mExhausted && current < std::max(0.f, maximum) * ExhaustionReserve);
    }

    inline void beginStrike(State& state, bool weak)
    {
        state.mGuardCostPaid = false;
        state.mExhaustedStrike = weak;
        if (weak)
            state.mExhausted = true;
    }

    inline float blockSkillMultiplier(float skill)
    {
        return 1.25f - .005f * std::clamp(skill, 0.f, 100.f);
    }

    inline float blockedFastFraction(State& state, double now)
    {
        state.mBlockedFastSeries = now - std::max(state.mLastBlockedFastAt, state.mLastMeleeAt) <= SeriesWindow
            ? std::min(6, state.mBlockedFastSeries + 1) : 1;
        state.mLastBlockedFastAt = now;
        return std::clamp(.05f * (state.mBlockedFastSeries - 1), .05f, .25f);
    }

    // Integrate only the portion of this frame after the recovery delay expires.
    inline float recoveryDuration(State& state, bool attacking, double now, float duration)
    {
        // A defender lowering its shield must not reset the attacker's series
        // while that attacker continues swinging. Only a real pause resets it.
        if (now - std::max(state.mLastBlockedFastAt, state.mLastMeleeAt) > SeriesWindow)
            state.mBlockedFastSeries = 0;
        if (attacking)
        {
            state.mLastMeleeAt = now;
            state.mRecoveryUntil = now + RecoveryDelay;
            return 0.f;
        }
        return static_cast<float>(std::clamp(now - state.mRecoveryUntil, 0., static_cast<double>(duration)));
    }
}

#endif
