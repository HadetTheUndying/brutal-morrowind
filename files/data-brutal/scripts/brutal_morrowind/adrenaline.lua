-- Physical health lost fills the gauge relative to the victim's maximum health.
-- Risk & Aggression mode (default) rewards sustained pressure, heavy/risky strikes
-- and clinch/parry ripostes, while draining charge on combat lulls, unblocked hits
-- and active combat healing. A power strike or locked projectile spends a full charge.
local self=require('openmw.self')
local core=require('openmw.core')
local types=require('openmw.types')
local ui=require('openmw.ui')
local I=require('openmw.interfaces')
local hud=require('scripts.brutal_morrowind.adrenaline_ui')
local fx=require('scripts.brutal_morrowind.adrenaline_fx')
local settings=require('scripts.brutal_morrowind.settings')
local CAPACITY,MULTIPLIER,MIN_STRENGTH=100,1,.8
local PERFECT_BLOCK_CLASSIC_GAIN=100*2/15
-- Environmental kick-over-ledge ragdoll bonus (a third of the gauge).
local BONUS_SHARE=1/3
-- Calibrated M2 Risk & Aggression profile (validated via Monte Carlo against real ESM encounters).
local AGGR_MIN_DAMAGE,AGGR_HEALTH_FRACTION=120,.85
local CLASSIC_MIN_DAMAGE,CLASSIC_HEALTH_FRACTION=60,2/3
local STYLE_FAST,STYLE_NORMAL,STYLE_CHARGED,STYLE_RISKY=.55,.85,1.05,1.30
local TEMPO_BASE,TEMPO_MAX=.72,1.15
local TEMPO_STEP_FAST,TEMPO_STEP_HEAVY=.03,.10
local TEMPO_WINDOW,TEMPO_DECAY_RATE,TEMPO_HIT_DROP=3.2,.25,.15
local MULTI_ENEMY_BONUS,MULTI_ENEMY_CAP=.06,.12
local STRONG_FOE_BONUS,LOW_HP_BONUS,COMBINED_MULT_CAP=.12,.12,1.40
local CLINCH_IMMEDIATE,CLINCH_RIPOSTE,CLINCH_RIPOSTE_WINDOW=4,14,2.4
local CLINCH_DR={1,.5,0}
local CLINCH_DR_RESET,CLINCH_LOSS_PENALTY=45,15
local PBLOCK_IMMEDIATE,PBLOCK_RIPOSTE,PBLOCK_RIPOSTE_WINDOW=2.5,6.5,2.2
local PBLOCK_DR={1,.5,.25,0}
local PBLOCK_DR_RESET=25
-- DM's base charge is 20 points: its 1-point loss every 20 simulation seconds
-- becomes 5 points on this percent gauge in combat. Outside combat, after a brief
-- grace period, the gauge drains much faster so charges stay inside one encounter.
-- In Risk & Aggression mode, disengaging without landing hits triggers lull decay.
local DECAY_INTERVAL,DECAY_AMOUNT=20,5
local OUT_OF_COMBAT_GRACE,OUT_OF_COMBAT_INTERVAL=5,1
local LULL_GRACE,LULL_DECAY_RATE=4.0,4.5
local ACTION_PAUSE_CAP=20.0
local DMG_PEN_PER_PCT,DMG_PEN_CAP=.35,16
local HEAL_PEN_PER_PCT,HEAL_LOCKOUT_DURATION=.50,2.5
local HEAL_LOCKOUT_THRESHOLD,HEAL_WINDOW_DECAY=3.0,2.0
-- Weak targets (critters or enemies far below the player's level/health) fill less adrenaline.
local WEAK_HEALTH_FLOOR,WEAK_HEALTH_SHARE=40,.6
local WEAK_LEVEL_GRACE,WEAK_LEVEL_STEP,WEAK_MIN_FACTOR=3,.10,.15
-- Keep the reference duration/factor, but start on the exact lethal receipt.
-- The user requested removing the late .2-second pause so the cut is readable.
local SLOW_DELAY,SLOW_DURATION,SLOW_FACTOR=0,2,.1
local meter,serial,gains,spent=0,0,0,0
local decayElapsed,outOfCombatElapsed,actionPauseElapsed=0,0,0
local tempo=TEMPO_BASE
local lastHitLandedAt,healLockoutUntil,clinchLossIgnoreUntil=-1e9,-1e9,-1e9
local recentHealedPct=0
local wasInCombat=false
local prevEffectiveHealth=nil
local prevActiveHealed=nil
local targetHistory,targetOrder={},{}
local dmgLossTotal,healLossTotal,clinchLossTotal,lullLossTotal=0,0,0,0
local slowAttackId
local slowActive,slowStarted,slowEnded=false,0,0
local reservation,reservedWeapon=nil,nil
local reservedProjectile=false
local pendingKick
local pendingThrow, loadingThrow
local superKicks,rejectedKicks,lastKickId=0,0,nil
local seen,seenOrder={},{}
local seenFinishers,finisherOrder={},{}
local arm,cancel,query
local arrestEffectState
local setEffectActive=types.Actor.setAdrenalineEffectActive
local checkPlayerCombat=types.Actor.isPlayerInCombat
local getCombatEnemies=types.Actor.getPlayerCombatEnemyCount
local getActiveHealed=types.Actor.getBrutalActiveHealed
local isStrikeCommitted=types.Actor.isBrutalStrikeCommitted
local isCombatAction=types.Actor.isBrutalCombatAction
local function inCombat()
    return checkPlayerCombat and checkPlayerCombat(self)==true or false
end
local function strikeCommitted()
    return isStrikeCommitted and isStrikeCommitted(self)==true or false
end
local function combatActionActive(inClinch)
    return inClinch==true or (isCombatAction and isCombatAction(self)==true or false)
end
local function combatEnemyCount()
    if getCombatEnemies then return math.max(0,getCombatEnemies(self) or 0) end
    return inCombat() and 1 or 0
end
local function isAggressive()
    return settings.get('adrenalineMode')~='classic'
end
local function gainRate()
    return (settings.get('adrenalineGainRate') or 100)/100
end
local function penaltyMode()
    return settings.get('adrenalinePenalties') or 'standard'
end
local function clinchState()
    return I.BrutalClinch and I.BrutalClinch.status() or nil
end
local function clinchActive(state)
    local s=state or clinchState()
    return s~=nil and s.active==true
end
local function effectivePlayerHealth()
    local stat=types.Actor.stats.dynamic.health(self)
    local cur,maxHp=stat.current,math.max(1,stat.base)
    local fortify=0
    if types.Actor.activeEffects and core.magic and core.magic.EFFECT_TYPE and core.magic.EFFECT_TYPE.FortifyHealth then
        local ok,eff=pcall(function()
            return types.Actor.activeEffects(self):getEffect(core.magic.EFFECT_TYPE.FortifyHealth)
        end)
        if ok and eff and type(eff.magnitude)=='number' then fortify=eff.magnitude end
    end
    return cur-fortify,maxHp,cur
end
local function drScale(tableRef,count)
    local idx=count+1
    return tableRef[idx] or tableRef[#tableRef] or 0
end
local function getTargetEntry(target,now,create)
    if not target or not target:isValid() or not target.id then return nil end
    local id=target.id
    local entry=targetHistory[id]
    if not entry and create then
        entry={clinchCount=0,clinchLastAt=-1e9,clinchRiposteUntil=-1e9,clinchRipostePts=0,
            pblockCount=0,pblockLastAt=-1e9,pblockRiposteUntil=-1e9,pblockRipostePts=0,touchedAt=now}
        targetHistory[id]=entry
        targetOrder[#targetOrder+1]=id
        if #targetOrder>32 then
            local oldest=table.remove(targetOrder,1)
            if oldest~=id then targetHistory[oldest]=nil end
        end
    elseif entry then
        entry.touchedAt=now
    end
    return entry
end
local function clearTransientCombatState()
    tempo=TEMPO_BASE
    lastHitLandedAt,healLockoutUntil,clinchLossIgnoreUntil=-1e9,-1e9,-1e9
    recentHealedPct=0
    actionPauseElapsed=0
    wasInCombat=false
    prevEffectiveHealth=nil
    prevActiveHealed=nil
    targetHistory,targetOrder={},{}
end
local function weakTargetFactor(target,targetMaxHealth)
    if not target or not target:isValid() or not types.Actor.objectIsInstance(target) then return 1 end
    local playerHealth=types.Actor.stats.dynamic.health(self).base
    local maxHealth=targetMaxHealth
    if type(maxHealth)~='number' or not (maxHealth>0) then
        maxHealth=types.Actor.stats.dynamic.health(target).base
    end
    local healthFactor=1
    if type(maxHealth)=='number' and maxHealth>0 then
        local refHealth=math.max(WEAK_HEALTH_FLOOR,
            (type(playerHealth)=='number' and playerHealth>0 and playerHealth or 0)*WEAK_HEALTH_SHARE)
        if maxHealth<refHealth then healthFactor=maxHealth/refHealth end
    end
    local levelFactor=1
    if type(maxHealth)~='number' or type(playerHealth)~='number' or maxHealth<playerHealth then
        local playerLevel=types.Actor.stats.level(self).current
        local targetLevel=types.Actor.stats.level(target).current
        if type(playerLevel)=='number' and type(targetLevel)=='number' then
            local gap=playerLevel-targetLevel-WEAK_LEVEL_GRACE
            if gap>0 then levelFactor=1-gap*WEAK_LEVEL_STEP end
        end
    end
    return math.max(WEAK_MIN_FACTOR,math.min(1,healthFactor,levelFactor))
end
local available=pcall(function()
    arm=types.Actor.armPowerStrike
    cancel=types.Actor.cancelPowerStrike
    query=types.Actor.getPowerStrikeToken
    assert(arm and cancel and query)
end)
local MELEE={}
for _,name in ipairs({'ShortBladeOneHand','LongBladeOneHand','LongBladeTwoHand','BluntOneHand','BluntTwoClose',
    'BluntTwoWide','SpearTwoWide','AxeOneHand','AxeTwoHand'}) do MELEE[types.Weapon.TYPE[name]]=true end
local function melee(weapon)
    return weapon~=nil and weapon:isValid() and types.Weapon.objectIsInstance(weapon)
        and MELEE[types.Weapon.record(weapon).type]==true
end
local function projectile(weapon)
    if not settings.get('dynamicProps') or not weapon or not weapon:isValid()
        or not types.Weapon.objectIsInstance(weapon) then return false end
    local kind=types.Weapon.record(weapon).type
    return kind==types.Weapon.TYPE.MarksmanBow or kind==types.Weapon.TYPE.MarksmanCrossbow
        or kind==types.Weapon.TYPE.MarksmanThrown
end
local function reservationSpent()
    -- Native melee resolution consumes the token before its asynchronous Lua
    -- receipt arrives, just as a projectile release does. Neither can reserve
    -- a second super action in that gap.
    return reservation and available and query(self,true)==reservation
end
local function visible()
    return settings.get('adrenalineEnabled') and not types.Actor.isDead(self) and not I.UI.getMode() and I.UI.isHudVisible()
        and types.Player.getControlSwitch(self,types.Player.CONTROL_SWITCH.Controls)
        and types.Player.getControlSwitch(self,types.Player.CONTROL_SWITCH.Fighting)
end
local function syncArrestEffect(show)
    local active=show and (meter>=CAPACITY or fx.isVisible() or slowAttackId~=nil)
    if setEffectActive and active~=arrestEffectState then
        setEffectActive(self,active)
        arrestEffectState=active
    end
end
local function clearReservation()
    if available then
        local nativeToken=query(self)
        if nativeToken~='' then cancel(self,nativeToken) end
        if reservation and reservation~=nativeToken then cancel(self,reservation) end
    end
    reservation,reservedWeapon,reservedProjectile=nil,nil,false
end
local function cancelSlowMotion(reason)
    if slowAttackId then
        core.sendGlobalEvent('BrutalAdrenalineSlowMotionCancel',
            {player=self,attackId=slowAttackId,reason=reason})
    end
    slowAttackId,slowActive=nil,false
end
local function disable()
    meter,decayElapsed,outOfCombatElapsed,actionPauseElapsed,pendingKick,pendingThrow=0,0,0,0,nil,nil
    clearTransientCombatState()
    clearReservation()
    cancelSlowMotion('disabled')
    hud.destroy();fx.destroy();syncArrestEffect(false)
end
local function reservationProtected(weapon)
    return reservation~=nil and reservedWeapon~=nil and reservedWeapon==weapon
        and settings.get('finisherEnabled') and visible() and not types.Actor.isDead(self)
        and not pendingKick and not pendingThrow and strikeCommitted()
end
local function deduct(amount)
    if not (amount>0) or meter<=0 then return 0 end
    local actual=math.min(meter,amount)
    meter=math.max(0,meter-actual)
    if meter<CAPACITY then
        local weapon=types.Actor.getEquipment(self)[types.Actor.EQUIPMENT_SLOT.CarriedRight]
        if not reservationProtected(weapon) then clearReservation() end
    end
    if meter<=0 then meter,decayElapsed=0,0 end
    return actual
end
local function update(dt)
    -- Loaded events are delivered before onUpdate. A release that succeeded
    -- before saving has already been handled, and an unlaunched prop is gone.
    if loadingThrow then pendingThrow,loadingThrow=nil,false end
    if not settings.get('adrenalineEnabled') then disable();return end
    if not settings.get('slowMotionEnabled') or not settings.get('finisherEnabled') then cancelSlowMotion('disabled') end
    local now=core.getSimulationTime()
    local aggressive=isAggressive()
    if types.Actor.isDead(self) then
        meter,decayElapsed,outOfCombatElapsed,actionPauseElapsed,pendingKick,pendingThrow=0,0,0,0,nil,nil
        clearTransientCombatState()
        cancelSlowMotion('death')
    else
        local combat=inCombat()
        local cState=clinchState()
        local inClinch=clinchActive(cState)
        local rawAction=combatActionActive(inClinch)
        local fullInCombat=combat and meter>=CAPACITY
        if combat and not wasInCombat then
            -- Grant a full engagement grace when entering combat with carried-over meter.
            if now-lastHitLandedAt>LULL_GRACE then lastHitLandedAt=now end
            actionPauseElapsed=0
        end
        wasInCombat=combat
        local actionActive=false
        if combat then
            if inClinch or fullInCombat then
                actionActive=inClinch
                if fullInCombat then actionPauseElapsed=0 end
            elseif rawAction then
                if actionPauseElapsed<ACTION_PAUSE_CAP then
                    actionPauseElapsed=math.min(ACTION_PAUSE_CAP,actionPauseElapsed+dt)
                    actionActive=true
                end
            end
        else
            actionPauseElapsed=0
        end
        if combat and (actionActive or fullInCombat) then
            -- Pause lull countdown during combat actions (up to ACTION_PAUSE_CAP=20s
            -- between hits when below 100%) and while holding a full (100%) charge in combat.
            lastHitLandedAt=math.max(lastHitLandedAt,now-LULL_GRACE+dt)
        end
        if recentHealedPct>0 then
            recentHealedPct=math.max(0,recentHealedPct-HEAL_WINDOW_DECAY*dt)
        end
        if aggressive and (now-lastHitLandedAt)>TEMPO_WINDOW then
            tempo=math.max(TEMPO_BASE,tempo-TEMPO_DECAY_RATE*dt)
        elseif not aggressive then
            tempo=1
        end
        -- Track unblocked damage taken (Fortify-adjusted) and active combat healing
        -- (RestoreHealth from spells/potions/scrolls/cast-when-used items only, excluding
        -- passive equipment regen, abilities, and AbsorbHealth lifesteal).
        local effHp,maxHp=effectivePlayerHealth()
        local curActiveHealed=getActiveHealed and getActiveHealed(self) or nil
        local inClinchLose=cState~=nil and cState.phase=='lose'
        if prevEffectiveHealth~=nil and combat and not pendingKick and not pendingThrow then
            local pMode=penaltyMode()
            local delta=effHp-prevEffectiveHealth
            local activeHealDelta=0
            if curActiveHealed~=nil then
                if prevActiveHealed~=nil and curActiveHealed>prevActiveHealed then
                    activeHealDelta=curActiveHealed-prevActiveHealed
                end
            elseif delta>.05 then
                activeHealDelta=delta
            end
            if pMode~='off' and delta<-.05 and not inClinchLose and now>clinchLossIgnoreUntil
                and meter<CAPACITY then
                local lostPct=100*(-delta)/maxHp
                local pen=math.min(DMG_PEN_CAP,lostPct*DMG_PEN_PER_PCT)
                dmgLossTotal=dmgLossTotal+deduct(pen)
                if aggressive then tempo=math.max(TEMPO_BASE,tempo-TEMPO_HIT_DROP) end
            end
            if pMode=='standard' and activeHealDelta>.05 then
                local healedPct=100*activeHealDelta/maxHp
                healLossTotal=healLossTotal+deduct(healedPct*HEAL_PEN_PER_PCT)
                recentHealedPct=recentHealedPct+healedPct
                if recentHealedPct>=HEAL_LOCKOUT_THRESHOLD then
                    healLockoutUntil=math.max(healLockoutUntil,now+HEAL_LOCKOUT_DURATION)
                    if aggressive then tempo=TEMPO_BASE end
                end
            end
        end
        prevEffectiveHealth=effHp
        prevActiveHealed=curActiveHealed

        if meter>0 and not pendingKick and not pendingThrow and settings.get('adrenalineDecay') then
            if combat then
                outOfCombatElapsed=0
                if meter>=CAPACITY then
                    -- Full charge stays locked in combat (only active healing, clinch loss,
                    -- leaving combat, or spending it can drain a ready charge).
                    decayElapsed=0
                elseif actionActive then
                    -- Pause combat decay and lull drain while actively attacking, winding up,
                    -- blocking/parrying, kicking, sliding, or clinching.
                elseif aggressive and (now-lastHitLandedAt)>=LULL_GRACE then
                    lullLossTotal=lullLossTotal+deduct(LULL_DECAY_RATE*dt)
                    decayElapsed=0
                else
                    decayElapsed=decayElapsed+dt
                    while decayElapsed>=DECAY_INTERVAL do
                        decayElapsed=decayElapsed-DECAY_INTERVAL
                        meter=math.max(0,meter-DECAY_AMOUNT)
                    end
                end
            else
                if outOfCombatElapsed<OUT_OF_COMBAT_GRACE then
                    outOfCombatElapsed=outOfCombatElapsed+dt
                    if outOfCombatElapsed>=OUT_OF_COMBAT_GRACE then
                        local overflow=outOfCombatElapsed-OUT_OF_COMBAT_GRACE
                        outOfCombatElapsed=OUT_OF_COMBAT_GRACE
                        meter=math.max(0,meter-DECAY_AMOUNT)
                        decayElapsed=overflow
                    end
                else
                    decayElapsed=decayElapsed+dt
                end
                if outOfCombatElapsed>=OUT_OF_COMBAT_GRACE then
                    while decayElapsed>=OUT_OF_COMBAT_INTERVAL do
                        decayElapsed=decayElapsed-OUT_OF_COMBAT_INTERVAL
                        meter=math.max(0,meter-DECAY_AMOUNT)
                    end
                end
            end
            if meter<=0 then meter,decayElapsed,outOfCombatElapsed=0,0,0 end
        else
            outOfCombatElapsed=0
        end
    end
    local weapon=types.Actor.getEquipment(self)[types.Actor.EQUIPMENT_SLOT.CarriedRight]
    if not settings.get('superKickEnabled') then pendingKick=nil end
    local ranged=projectile(weapon)
    local eligible=settings.get('finisherEnabled') and available and not pendingKick and not pendingThrow
        and meter>=CAPACITY and visible() and types.Actor.canMove(self)
        and not clinchActive()
        and not types.Actor.isSwimming(self) and types.Actor.getStance(self)==types.Actor.STANCE.Weapon
        and (ranged or melee(weapon))
    if not eligible then
        if not reservationProtected(weapon) then clearReservation() end
        return
    end
    if reservedWeapon and reservedWeapon~=weapon then clearReservation() end
    if not reservation then
        serial=serial+1
        reservation=('brutal:%s:%d'):format(tostring(core.getSimulationTime()),serial)
        reservedWeapon=weapon
        reservedProjectile=ranged
    end
    if query(self)~=reservation then arm(self,reservation,MULTIPLIER,MIN_STRENGTH) end
end
-- Reserve at the actual foot contact, cancelling the charged sword channel.
-- A native receipt spends only after a real ragdoll handoff. Rejected targets
-- retain the charge; a miss never reserves it in the first place.
local function reserveSuperKick(id)
    if not settings.get('superKickEnabled') or not settings.get('adrenalineEnabled') or not settings.get('ragdollEnabled')
        or pendingKick or pendingThrow or reservationSpent() or meter<CAPACITY or not visible() or not types.Actor.canMove(self)
        or types.Actor.isSwimming(self) or type(id)~='number' or id<1 or id%1~=0
        or id>9007199254740991 then return false end
    clearReservation()
    pendingKick=id
    return true
end
local function superKickResolved(e)
    if not settings.get('adrenalineEnabled') or not settings.get('superKickEnabled') then pendingKick=nil;return end
    if not pendingKick or e.kickId~=pendingKick then return end
    lastKickId,pendingKick=e.kickId,nil
    if e.accepted~=true then rejectedKicks=rejectedKicks+1;return end
    meter,decayElapsed,outOfCombatElapsed=0,0,0
    spent,superKicks=spent+1,superKicks+1
    clearReservation()
    self:sendEvent('BrutalAdrenalineSpent',{kickId=e.kickId,superKick=true})
end
local perfectBlocks=0
local function add(amount,ignoreLockout)
    if not (amount>0) then return end
    local now=core.getSimulationTime()
    if not ignoreLockout and now<healLockoutUntil then return end
    local before=meter
    meter=math.min(CAPACITY,meter+amount)
    if meter>=CAPACITY-.001 then meter=CAPACITY end
    if meter>before then decayElapsed,outOfCombatElapsed=0,0 end
    gains=gains+1
    if before<CAPACITY and meter>=CAPACITY then self:sendEvent('BrutalAdrenalineReady',{}) end
end
local function damaged(e)
    if not settings.get('adrenalineEnabled') then return end
    if types.Actor.isDead(self) or not e.successful or not e.targetWasAlive
        or not e.target or not e.target:isValid() or not types.Actor.objectIsInstance(e.target)
        or type(e.healthDamage)~='number' or not (e.healthDamage>0)
        or type(e.targetMaxHealth)~='number' or not (e.targetMaxHealth>0) then return end
    if e.sourceType~='ranged' and (e.sourceType~='melee' or not melee(e.weapon)) then return end
    if e.powered then return end
    -- Native attack IDs deduplicate hits and tie guided shots to their launch receipt.
    if not e.attackId or e.attackId==0 or seen[e.attackId] then return end
    seen[e.attackId]=true;seenOrder[#seenOrder+1]=e.attackId
    if #seenOrder>128 then seen[table.remove(seenOrder,1)]=nil end
    local now=core.getSimulationTime()
    local aggressive=isAggressive()
    local rate=gainRate()
    local minDmg=aggressive and AGGR_MIN_DAMAGE or CLASSIC_MIN_DAMAGE
    local hpFrac=aggressive and AGGR_HEALTH_FRACTION or CLASSIC_HEALTH_FRACTION
    local damageToFill=math.max(minDmg,hpFrac*e.targetMaxHealth)
    local wf=weakTargetFactor(e.target,e.targetMaxHealth)
    local baseGain=CAPACITY*e.healthDamage/damageToFill*wf*rate
    if aggressive then
        local risky=e.fast~=true and (e.rush==true or e.slide==true or e.fall==true
            or (e.sourceType=='ranged' and e.headHit==true))
        local charged=e.charged==true or (e.fast~=true and type(e.strength)=='number' and e.strength>=.8)
        local styleMult=e.fast==true and STYLE_FAST or (risky and STYLE_RISKY or (charged and STYLE_CHARGED or STYLE_NORMAL))
        local extraEnemies=math.max(0,combatEnemyCount()-1)
        local multiBonus=math.min(MULTI_ENEMY_CAP,extraEnemies*MULTI_ENEMY_BONUS)
        local _,playerMaxHp,playerCurHp=effectivePlayerHealth()
        local strongBonus=0
        if e.targetMaxHealth>playerMaxHp*1.25 then
            strongBonus=STRONG_FOE_BONUS*math.min(1,(e.targetMaxHealth/playerMaxHp-1.25)/1.25)
        end
        local lowHpBonus=(playerCurHp/playerMaxHp<.40 and now>=healLockoutUntil) and LOW_HP_BONUS or 0
        local totalMult=math.min(COMBINED_MULT_CAP,styleMult*tempo+multiBonus+strongBonus+lowHpBonus)
        add(baseGain*totalMult)
        local step=e.fast==true and TEMPO_STEP_FAST or TEMPO_STEP_HEAVY
        tempo=math.min(TEMPO_MAX,tempo+step)
        -- Claim any riposte bonus banked on this target from a recent clinch or perfect shield block.
        local entry=getTargetEntry(e.target,now,false)
        if entry then
            if now<=entry.clinchRiposteUntil and entry.clinchRipostePts>0 then
                add(entry.clinchRipostePts)
                entry.clinchRipostePts,entry.clinchRiposteUntil=0,-1e9
            end
            if now<=entry.pblockRiposteUntil and entry.pblockRipostePts>0 then
                add(entry.pblockRipostePts)
                entry.pblockRipostePts,entry.pblockRiposteUntil=0,-1e9
            end
        end
    else
        add(baseGain)
    end
    lastHitLandedAt=now
    actionPauseElapsed=0
end
-- The player's shield met a blow inside the perfect window (native receipt).
local seenBlocks,blockOrder={},{}
local function perfectBlock(e)
    if not settings.get('adrenalineEnabled') or types.Actor.isDead(self) then return end
    local id=e and e.attackId
    if id and id~=0 then
        if seenBlocks[id] then return end
        seenBlocks[id]=true;blockOrder[#blockOrder+1]=id
        if #blockOrder>64 then seenBlocks[table.remove(blockOrder,1)]=nil end
    end
    perfectBlocks=perfectBlocks+1
    actionPauseElapsed=0
    local attacker=e and e.attacker
    local wf=weakTargetFactor(attacker)
    local rate=gainRate()
    if isAggressive() then
        local now=core.getSimulationTime()
        local entry=getTargetEntry(attacker,now,true)
        local dr=1
        if entry then
            if now-entry.pblockLastAt>PBLOCK_DR_RESET then entry.pblockCount=0 end
            dr=drScale(PBLOCK_DR,entry.pblockCount)
            entry.pblockCount=entry.pblockCount+1
            entry.pblockLastAt=now
            entry.pblockRiposteUntil=now+PBLOCK_RIPOSTE_WINDOW
            entry.pblockRipostePts=PBLOCK_RIPOSTE*dr*wf*rate
        end
        add(PBLOCK_IMMEDIATE*dr*wf*rate)
    else
        add(PERFECT_BLOCK_CLASSIC_GAIN*wf*rate)
    end
end
local function clinchAdrenaline(e)
    if not settings.get('adrenalineEnabled') or types.Actor.isDead(self) or not e then return end
    local now=core.getSimulationTime()
    local target=e.target
    if e.result=='win' then
        actionPauseElapsed=0
        local wf=weakTargetFactor(target)
        local rate=gainRate()
        if isAggressive() then
            local entry=getTargetEntry(target,now,true)
            local dr=1
            if entry then
                if now-entry.clinchLastAt>CLINCH_DR_RESET then entry.clinchCount=0 end
                dr=drScale(CLINCH_DR,entry.clinchCount)
                entry.clinchCount=entry.clinchCount+1
                entry.clinchLastAt=now
                entry.clinchRiposteUntil=now+CLINCH_RIPOSTE_WINDOW
                entry.clinchRipostePts=CLINCH_RIPOSTE*dr*wf*rate
            end
            add(CLINCH_IMMEDIATE*dr*wf*rate)
        else
            add(CAPACITY*BONUS_SHARE*wf*rate)
        end
    elseif e.result=='lose' then
        clinchLossIgnoreUntil=now+.15
        if penaltyMode()~='off' then
            clinchLossTotal=clinchLossTotal+deduct(CLINCH_LOSS_PENALTY)
        end
        if isAggressive() then
            tempo=math.max(TEMPO_BASE,tempo-TEMPO_HIT_DROP)
        end
    end
end
local function beginSlowMotion(attackId)
    if slowAttackId or not visible() then return end
    slowAttackId=attackId
    core.sendGlobalEvent('BrutalAdrenalineSlowMotion',
        {player=self,attackId=attackId,duration=SLOW_DURATION,factor=SLOW_FACTOR})
end
local function confirmedFinisher(e)
    if not settings.get('finisherEnabled') or not settings.get('adrenalineEnabled') or not settings.get('slowMotionEnabled') then return end
    if not e.powered or not e.deadAfter or not e.successful or not e.targetWasAlive
        or e.sourceType~='melee' or not e.target or not e.target:isValid()
        or not types.Actor.objectIsInstance(e.target) or not melee(e.weapon)
        or type(e.healthDamage)~='number' or e.healthDamage<=0
        or not e.attackId or e.attackId==0 or seenFinishers[e.attackId] then return end
    seenFinishers[e.attackId]=true;finisherOrder[#finisherOrder+1]=e.attackId
    if #finisherOrder>128 then seenFinishers[table.remove(finisherOrder,1)]=nil end
    beginSlowMotion(e.attackId)
end
-- Fill the gauge at once (the console), or set it to an
-- amount. Readiness plays the usual cue and the fullscreen effect follows the ready state.
local function fill(amount)
    if not settings.get('adrenalineEnabled') or types.Actor.isDead(self) then return false end
    local before=meter
    meter,decayElapsed,outOfCombatElapsed,actionPauseElapsed=math.max(0,math.min(CAPACITY,tonumber(amount) or CAPACITY)),0,0,0
    lastHitLandedAt=core.getSimulationTime()
    if meter<CAPACITY then clearReservation() end
    if before<CAPACITY and meter>=CAPACITY then self:sendEvent('BrutalAdrenalineReady',{}) end
    syncArrestEffect(visible())
    return true
end
local function resolved(e,ranged)
    if not settings.get('adrenalineEnabled') or not settings.get('finisherEnabled') then clearReservation();return end
    if not (ranged or e.powered) or not e.attackId or e.attackId==0 or seen[e.attackId] then return end
    seen[e.attackId]=true;seenOrder[#seenOrder+1]=e.attackId
    if #seenOrder>128 then seen[table.remove(seenOrder,1)]=nil end
    -- Native receipts authenticate the swing. DM spends on a living opponent's
    -- contact (including a parry), while an empty swing retains the charge.
    if not ranged and not e.successful and not e.blocked then clearReservation();return end
    -- Do not require a current reservation: a menu/cancel event can arrive after
    -- an already-resolved native strike but before its notification reaches Lua.
    meter,decayElapsed,outOfCombatElapsed=0,0,0;spent=spent+1
    clearReservation()
    self:sendEvent('BrutalAdrenalineSpent',{attackId=e.attackId,token=e.token,source=ranged and 'projectile' or nil})
end
local function projectileFinisher(e)
    if e.phase=='launched' then
        resolved(e,true)
    elseif e.phase=='approach' and settings.get('finisherEnabled') and settings.get('slowMotionEnabled')
        and settings.get('dynamicProps') then
        beginSlowMotion(e.attackId)
    end
end
local function applyThrowSpend()
    meter,decayElapsed,outOfCombatElapsed=0,0,0;spent=spent+1
    clearReservation()
    self:sendEvent('BrutalAdrenalineSpent',{source='throw'})
    syncArrestEffect(visible())
    return true
end
local function canReserveThrow()
    return settings.get('adrenalineEnabled') and not types.Actor.isDead(self)
        and meter>=CAPACITY and not pendingKick and not pendingThrow and not reservationSpent()
end
local function spendThrow()
    return canReserveThrow() and applyThrowSpend()
end
local function reserveThrow(id)
    if not canReserveThrow() or type(id)~='number' or id<1 or id%1~=0 or id>9007199254740991 then return false end
    clearReservation()
    pendingThrow=id
    return true
end
local function throwResolved(e)
    if not pendingThrow or e.throwId~=pendingThrow then return end
    pendingThrow=nil
    if e.released==true and settings.get('adrenalineEnabled') and not types.Actor.isDead(self) then
        applyThrowSpend()
    end
end
return {
    interfaceName='BrutalAdrenaline',
    interface={version=10,bonus=function() self:sendEvent('BrutalAdrenalineBonus',{}) end,fill=fill,
        reserveSuperKick=reserveSuperKick,spendThrow=spendThrow,reserveThrow=reserveThrow,
        cancelThrow=function(id) throwResolved({throwId=id,released=false}) end,status=function()
        local now=core.getSimulationTime()
        local aggressive=isAggressive()
        return {amount=meter,capacity=CAPACITY,ready=meter>=CAPACITY and not pendingKick and not pendingThrow and not reservationSpent(),apiAvailable=available,
            superKickPending=pendingKick,superKicks=superKicks,rejectedKicks=rejectedKicks,lastKickId=lastKickId,
            token=available and query(self) or '',gains=gains,spent=spent,hudVisible=hud.isVisible(),
            fxVisible=fx.isVisible(),decayElapsed=decayElapsed,decayInterval=DECAY_INTERVAL,
            inCombat=inCombat(),outOfCombatElapsed=outOfCombatElapsed,
            outOfCombatGrace=OUT_OF_COMBAT_GRACE,outOfCombatInterval=OUT_OF_COMBAT_INTERVAL,
            arrestDeferred=arrestEffectState==true,
            decayAmount=DECAY_AMOUNT,mode=aggressive and 'aggressive' or 'classic',
            gainRate=settings.get('adrenalineGainRate'),penalties=penaltyMode(),
            tempo=aggressive and tempo or 1,
            lullActive=aggressive and inCombat() and meter<CAPACITY
                and not (clinchActive() or (combatActionActive(false) and actionPauseElapsed<ACTION_PAUSE_CAP))
                and (now-lastHitLandedAt)>=LULL_GRACE,
            fullLocked=inCombat() and meter>=CAPACITY,
            actionPaused=inCombat() and (clinchActive() or (combatActionActive(false) and actionPauseElapsed<ACTION_PAUSE_CAP)),
            actionPauseElapsed=actionPauseElapsed,
            actionPauseCap=ACTION_PAUSE_CAP,
            strikeCommitted=strikeCommitted(),
            healLocked=now<healLockoutUntil,
            dmgLossTotal=dmgLossTotal,healLossTotal=healLossTotal,clinchLossTotal=clinchLossTotal,lullLossTotal=lullLossTotal,
            perfectBlocks=perfectBlocks,
            slowPending=slowAttackId~=nil and not slowActive,slowActive=slowActive,slowStarted=slowStarted,slowEnded=slowEnded,
            slowDelay=SLOW_DELAY,slowDuration=SLOW_DURATION,slowFactor=SLOW_FACTOR}
    end},
    eventHandlers={BrutalDamagingHit=damaged,BrutalMeleeResolved=resolved,
        BrutalProjectileFinisher=projectileFinisher,
        BrutalSuperKickResolved=superKickResolved,
        BrutalObjectThrowResolved=throwResolved,
        BrutalAdrenalineFill=function() fill() end,
        BrutalClinchAdrenaline=clinchAdrenaline,
        -- Environmental kick that drops an opponent over a ledge or into an obstacle.
        BrutalAdrenalineBonus=function(e)
            if settings.get('adrenalineEnabled') and not types.Actor.isDead(self) then
                add(CAPACITY*BONUS_SHARE*weakTargetFactor(e and e.target)*gainRate())
            end
        end,
        BrutalPerfectShieldBlock=perfectBlock,
        BrutalFinisherConfirmed=confirmedFinisher,
        BrutalAdrenalineSlowMotionStarted=function(e)
            if not settings.get('adrenalineEnabled') or not settings.get('slowMotionEnabled') then cancelSlowMotion('disabled');return end
            if e.attackId==slowAttackId then slowActive=true;slowStarted=slowStarted+1 end
        end,
        BrutalAdrenalineSlowMotionEnded=function(e)
            if e.attackId==slowAttackId then slowAttackId,slowActive=nil,false;slowEnded=slowEnded+1 end
        end,
        BrutalAdrenalineSlowMotionRejected=function(e)
            if e.attackId==slowAttackId then slowAttackId,slowActive=nil,false end
        end,
    },
    engineHandlers={
        onUpdate=update,
        -- Console: "adrenaline" fills the gauge, "adrenaline 0".."adrenaline 100" sets it (the
        -- engine forwards these to Lua); luap: I.BrutalAdrenaline.fill(amount).
        onConsoleCommand=function(mode,command)
            local amount=mode=='' and command:lower():match('^%s*adrenaline%s*(%d*)%s*$')
            if not amount then return end
            if fill(amount~='' and tonumber(amount) or nil) then
                ui.printToConsole(('Adrenaline %d/%d'):format(meter,CAPACITY),ui.CONSOLE_COLOR.Success)
            else ui.printToConsole('Adrenaline: the player is dead',ui.CONSOLE_COLOR.Error) end
        end,
        onFrame=function(dt)
            if not settings.get('adrenalineEnabled') then disable();return end
            if not settings.get('finisherEnabled') then clearReservation() end
            if not settings.get('superKickEnabled') then pendingKick=nil end
            if not settings.get('slowMotionEnabled') or not settings.get('finisherEnabled') then cancelSlowMotion('disabled') end
            -- Menus may pause simulation updates, so cancel and hide here too.
            local show=visible()
            if not show then clearReservation();cancelSlowMotion('hidden') end
            hud.draw(meter,CAPACITY,show and settings.get('adrenalineHudEnabled'),core.getRealTime())
            if settings.get('adrenalineFxEnabled') then fx.draw(meter>=CAPACITY,show,core.getSimulationTime(),dt)
            else fx.destroy() end
            syncArrestEffect(show)
        end,
        -- A save between contact and its queued receipt must not duplicate a
        -- reserved charge. Pending attacks themselves are transient on reload.
        onSave=function()
            return {amount=(pendingKick or reservationSpent()) and 0 or meter,decayElapsed=decayElapsed,
                outOfCombatElapsed=outOfCombatElapsed,throwId=pendingThrow}
        end,
        onLoad=function(data)
            pendingKick,lastKickId=nil,nil
            pendingThrow=data and type(data.throwId)=='number' and data.throwId or nil
            loadingThrow=pendingThrow~=nil
            superKicks,rejectedKicks=0,0
            clearReservation()
            cancelSlowMotion('load')
            clearTransientCombatState()
            dmgLossTotal,healLossTotal,clinchLossTotal,lullLossTotal=0,0,0,0
            local value=data and data.amount or 0
            meter=type(value)=='number' and value==value and math.max(0,math.min(CAPACITY,value)) or 0
            local decay=data and data.decayElapsed or 0
            decayElapsed=type(decay)=='number' and decay==decay and math.max(0,math.min(DECAY_INTERVAL,decay)) or 0
            local ooc=data and data.outOfCombatElapsed or 0
            outOfCombatElapsed=type(ooc)=='number' and ooc==ooc and math.max(0,math.min(OUT_OF_COMBAT_GRACE,ooc)) or 0
            lastHitLandedAt=core.getSimulationTime()
            gains,spent,serial=0,0,0
            slowStarted,slowEnded=0,0
            seen,seenOrder={},{}
            seenBlocks,blockOrder,perfectBlocks={},{},0
            seenFinishers,finisherOrder={},{}
            hud.destroy()
            fx.destroy()
            arrestEffectState=nil
            syncArrestEffect(visible())
        end,
    },
}
