return function(mod)
  local opacityLevels = {opaque=1, light=0.85, medium=0.70, high=0.55}
  mod.options:define({
    {key="battle_menu_opacity", label="BATTLE MENU OPACITY", type="choice", default="medium",
      choices={{"100% (Opaque)","opaque"},{"85%","light"},{"70%","medium"},{"55%","high"}}},
  })
  local BattleChrome = require("src.ui.game3.battle_chrome")
  local menuShader
  local function translucent(draw, opacity)
    return function(...)
      local g = love.graphics
      if not menuShader then
        local ok, shader = pcall(g.newShader, [[
          extern float panelOpacity;
          vec4 effect(vec4 tint, Image tex, vec2 uv, vec2 screen) {
            vec4 pixel = Texel(tex, uv) * tint;
            return vec4(pixel.rgb, pixel.a * panelOpacity);
          }
        ]])
        menuShader = ok and shader or false
      end
      if not menuShader then return draw(...) end
      local previous = g.getShader()
      menuShader:send("panelOpacity", opacity)
      g.setShader(menuShader)
      local ok, err = pcall(draw, ...)
      g.setShader(previous)
      if not ok then error(err, 0) end
    end
  end
  local Battle = require("src.core.game3.battle")
  local Ui = require("src.core.game3.battle.ui")
  local Background = require("src.core.game3.battle.bg")
  local Encounters = require("src.core.game3.encounters")
  local Pokemon = require("src.core.game3.pokemon")
  local Sprite = require("src.import.pmd.Sprite")
  local cache = {}
  local poseTicks
  local function art(species)
    if cache[species] then return cache[species] end
    local name = Pokemon.keyName(species)
    local key = name and name:lower()
    local entry = key and mod.packs:entry("pmd_red", "sprites", key)
    if not entry then
      local dex = Pokemon.national(species)
      for id, candidate in pairs(mod.packs:entries("pmd_red", "sprites") or {}) do
        if type(candidate) == "table" and candidate.sprite and candidate.sprite.dexNumber == dex then
          key, entry = candidate.id or id, candidate
          break
        end
      end
    end
    if not (entry and entry.sprite) then return end
    local metadata = mod.packs:metadata("pmd_red", "sprites", key)
    if not metadata then return end
    local image = love.graphics.newImage(Sprite.definition(entry).image)
    image:setFilter("nearest", "nearest")
    local result = {image=image, renderer=Sprite.new(entry, metadata), frames={}, quads={}}
    local ok, pixels = pcall(love.image.newImageData, Sprite.definition(entry).image)
    if ok then result.pixels = pixels end
    cache[species] = result
    return result
  end

  local function papermonImage(art)
    if art.paperImage ~= nil then return art.paperImage or art.image end
    local ok, image = pcall(function()
      local pixels = art.pixels:clone()
      pixels:mapPixel(function(_, _, r, g, b, alpha)
        local gray = 0.2126*r + 0.7152*g + 0.0722*b
        local lift = 0.08 * (1 - math.min(1, gray / 0.4))
        local function soften(channel)
          return math.min(1, channel*0.84 + gray*0.16 + lift)
        end
        return soften(r), soften(g), soften(b), alpha
      end)
      local result = love.graphics.newImage(pixels)
      result:setFilter("nearest", "nearest")
      return result
    end)
    art.paperImage = ok and image or false
    return art.paperImage or art.image
  end

  local function portrait(species, back)
    local sprite = art(species)
    if not sprite then return end
    sprite.renderer.pmdTicks = poseTicks(back and "player" or "enemy")
    local pose = sprite.renderer:getPoseGeometry(back and "right" or "left")
    local key = table.concat({pose.x,pose.y,pose.anchorX,pose.anchorY}, ":")
    if sprite.frames[key] then return sprite.frames[key] end
    local g = love.graphics
    local canvas = g.newCanvas(64, 64)
    canvas:setFilter("nearest", "nearest")
    local quad = g.newQuad(pose.x, pose.y, pose.width, pose.height, sprite.image:getDimensions())
    g.push("all")
    g.setCanvas(canvas)
    g.origin()
    g.setScissor()
    g.setShader()
    g.setColor(1,1,1,1)
    g.setBlendMode("alpha", "alphamultiply")
    g.clear(0,0,0,0)
    local scale = math.min(1, 58 / math.max(pose.width, pose.height))
    g.draw(sprite.image, quad, 32-pose.anchorX*scale, 47-pose.anchorY*scale, 0, scale, scale)
    g.pop()
    local frame = {image=canvas}
    sprite.frames[key] = frame
    return frame
  end

  local Display = require("src.core.game3.display")
  local Renderer = require("src.render.Renderer")
  local Oam = require("src.core.game3.oam")
  local TrainerPic = require("src.core.game3.trainer_pic")
  local Player = require("src.core.game3.player")
  local Collision = require("src.core.game3.collision")
  local Effects = require("src.core.game3.field_effects")
  local Pipelines = require("src.render.Pipelines")
  local Anim = require("src.core.game3.battle.anim")
  local BallOpen = require("src.core.game3.battle.ball_open")
  local Audio = require("src.core.game3.audio")
  local moveBattle, moveVM, moveTiming
  local moveId, moveMiss, moveData, generalEffect
  local launchingTiming
  local launchMove,launchGeneral,playSe=Anim.launchMove,Anim.launchGeneral,Audio.playSe

  local function effectProgress(timing, fallback, now)
    if timing.soundDuration then
      local progress = timing.progressAtSound or 0
      local fraction = math.max(0, math.min(1, (now-timing.soundStarted)/timing.soundDuration))
      return progress+(1-progress)*fraction
    end
    return math.max(0, math.min(1,(now-timing.started)/fallback))
  end

  local function trackSound(id, ...)
    local result=playSe(id,...)
    local timing=launchingTiming
    if not timing then
      local vm=Anim.vm()
      if vm and vm.active and generalEffect and generalEffect.battle==Battle._st
          and generalEffect.vm==vm then
        timing=generalEffect.timing
      elseif vm and vm.active and moveBattle==Battle._st and moveVM==vm then
        timing=moveTiming
      end
    end
    if result and timing and not timing.soundDuration then
      local ok,frames=pcall(Audio.seDurationFrames,id)
      if ok and type(frames)=="number" and frames>0 then
        -- Continue from the visible pose when a delayed sound starts.
        -- An effect that already finished stays finished.
        timing.progressAtSound=timing.lastProgress
        timing.soundStarted=love.timer.getTime()
        timing.soundDuration=frames/60
      end
    end
    return result
  end

  local function launchWithTiming(launch,timing,...)
    local previous=launchingTiming
    launchingTiming=timing
    local ok,result=pcall(launch,...)
    launchingTiming=previous
    if not ok then error(result,0) end
    return result
  end

  local function trackMove(id, opts, ...)
    generalEffect=nil
    local timing={started=love.timer.getTime()}
    local result=launchWithTiming(launchMove,timing,id,opts,...)
    moveBattle,moveVM,moveTiming=Battle._st,Anim.vm(),timing
    moveId,moveMiss=tonumber(id),opts and opts.miss
    local ok,data=pcall(Pokemon.battleMove,moveId)
    moveData=ok and data or nil
    return result
  end

  local function trackGeneral(name, opts, ...)
    moveBattle,moveVM,moveTiming=nil,nil,nil
    generalEffect=nil
    if name~="STATS_CHANGE" and name~="LEECH_SEED_DRAIN" then
      return launchGeneral(name,opts,...)
    end
    local timing={started=love.timer.getTime()}
    local result=launchWithTiming(launchGeneral,timing,name,opts,...)
    local arg=tonumber(opts and opts.animArg) or 0
    local down=arg>=22 and arg<=28 or arg>=46 and arg<=52 or arg==57 or arg==58
    local receiver=opts and opts.attackerSide or "player"
    local style=down and "statDown" or "statUp"
    if name=="LEECH_SEED_DRAIN" then
      receiver=arg%256==0 and "player" or "enemy"
      style="drain"
    end
    generalEffect={battle=Battle._st,vm=Anim.vm(),side=receiver,style=style,timing=timing}
    return result
  end
  Audio.playSe=trackSound
  Anim.launchGeneral=trackGeneral
  Anim.launchMove=trackMove

  poseTicks = function(side)
    if moveBattle==Battle._st and moveVM and moveVM==Anim.vm() and moveVM:attackerSide()==side then
      local elapsed=love.timer.getTime()-moveTiming.started
      if moveVM.active or moveTiming.soundDuration
          and love.timer.getTime()<moveTiming.soundStarted+moveTiming.soundDuration then
        return math.floor(elapsed*60)
      end
    end
    return 0
  end
  local directions = {
    up={0,-1,"down"}, down={0,1,"up"}, left={-1,0,"right"}, right={1,0,"left"},
  }
  local Objects = require("src.core.game3.objects")
  local function trainerFormation(game, px, py)
    local nearby, occupied = nil, {}
    local space = package.loaded["src.core.game3.scripting.space"]
    local lastTalked
    if space and space.store and space.vm and space.vm.ctx then
      local flags = require("src.core.game3.scripting.flags")
      local ctx = require("src.core.game3.scripting.ctx")
      lastTalked = flags.getVar(space.store, space.vm.ctx, ctx.VAR_LAST_TALKED)
    end
    local bestOpponentScore
    local facing = directions[Player.facing]
    for _, object in ipairs(Objects.forDraw()) do
      if object.cellX and object.cellY then
        occupied[object.cellX..":"..object.cellY] = object
        local dx, dy = object.cellX-px, object.cellY-py
        local distance = math.abs(dx)+math.abs(dy)
        local trainerType = tonumber(object.trainerType or object.def and object.def.trainerType) or 0
        local directlyAhead = facing and dx==facing[1] and dy==facing[2]
        local score
        if distance>0 and distance<=6 then
          if lastTalked and lastTalked>0 and tonumber(object.localId)==lastTalked then score=distance
          elseif directlyAhead then score=10
          elseif trainerType>0 then score=20+distance end
        end
        if score and (not bestOpponentScore or score<bestOpponentScore) then
          nearby,bestOpponentScore=object,score
        end
      end
    end
    if not nearby then return end
    local elevation=Collision.elevationAt(px,py)
    local best,bestScore
    for y=py-4,py+4 do for x=px-4,px+4 do
      for _,facing in ipairs({"up","down","left","right"}) do
        local step=directions[facing]
        local dx,dy=step[1],step[2]
        local clear=true
        for offset=0,4 do
          local tx,ty=x+offset*dx,y+offset*dy
          local object=occupied[tx..":"..ty]
          if (object and object~=nearby) or Collision.warpAt(tx,ty)
              or not Collision.inBounds(tx,ty) or not Collision.isWalkable(tx,ty)
              or Collision.elevationMismatchOn(Collision._mapDef,elevation,tx,ty)
              or offset>0 and Collision.directionallyImpassable(tx-dx,ty-dy,tx,ty,facing) then
            clear=false
            break
          end
        end
        if clear then
          local score=math.abs(x-px)+math.abs(y-py)
            +math.abs(x+4*dx-nearby.cellX)+math.abs(y+4*dy-nearby.cellY)
            +(facing==Player.facing and 0 or 0.25)
          if not bestScore or score<bestScore then
            bestScore=score
            best={x=x,y=y,dx=dx,dy=dy,facing=facing,opposite=step[3],opponent=nearby}
          end
        end
      end
    end end
    return best
  end

  local function formation(game)
    local facing = Player.facing
    local step = directions[facing]
    if not step or not Player.cellX or Player.surfing or not Player.cellY then return end
    local dx, dy = step[1], step[2]
    local x,y = Player.cellX,Player.cellY
    if not Battle._st.wild then return trainerFormation(game,x,y) end
    local elevation = Collision.elevationAt(x,y)
    local function clear(fromX,fromY,toX,toY,dir)
      return not Collision.warpAt(toX,toY) and Collision.canEnter(game,toX,toY,{
        fromX=fromX,fromY=fromY,dir=dir,elevation=elevation,surfing=false,
      })
    end
    for retreat=0,2 do
      if retreat>0 then
        if not clear(x,y,x-dx,y-dy,step[3]) then break end
        x,y=x-dx,y-dy
      end
      if clear(x,y,x+dx,y+dy,facing)
          and clear(x+dx,y+dy,x+2*dx,y+2*dy,facing)
          and clear(x+2*dx,y+2*dy,x+3*dx,y+3*dy,facing) then
        return {x=x,y=y,dx=dx,dy=dy,facing=facing,opposite=step[3]}
      end
    end
  end

  local levelBattle, levelMon, lastLevel, levelStarted
  local LevelUpStreaks = require("src.core.game3.battle.level_up_streaks")

  local function levelEffect(layout, st, actors)
    local battler=st.player
    local mon=battler and battler.mon
    local presentation=Anim.present("player")
    local level=tonumber(presentation and presentation.displayLevel or mon and mon.level)
    if levelBattle~=st or levelMon~=mon then
      levelBattle,levelMon,lastLevel,levelStarted=st,mon,level,nil
    elseif level then
      if lastLevel and level>lastLevel then levelStarted=love.timer.getTime() end
      lastLevel=level
    end
    if not levelStarted then return end
    local progress=(love.timer.getTime()-levelStarted)/1.15
    if progress>=1 then levelStarted=nil; return end
    local renderer={}
    function renderer:drawSize() return 72,72,1 end
    function renderer:draw(px,py,camX,camY)
      local g=love.graphics
      local x,y=px-camX+8,py-camY-2-progress*10
      local alpha=math.min(1,(1-progress)*4)
      g.push("all")
      for i=0,3 do
        local angle=i*math.pi/2+progress*2
        local sx,sy=x+math.cos(angle)*(5+progress*11),y+math.sin(angle)*5
        g.setColor(1,.83,.31,alpha)
        g.line(sx-3,sy,sx+3,sy)
        g.line(sx,sy-3,sx,sy+3)
      end
      g.setColor(1,1,1,1)
      g.pop()
    end
    local x,y=(layout.x+layout.dx)*16,(layout.y+layout.dy)*16
    actors[#actors+1]={kind="gen3_field_battles",effect=true,x=x,y=y,
      sortY=y+2,i=96201,facing=layout.facing,renderer=renderer}
  end

  local opponentThrows = setmetatable({}, {__mode="k"})
  local moveStyles = { [33]="contact", [55]="projectile", [45]="status", [71]="drain", [72]="drain", [138]="drain", [141]="drain", [202]="drain" }
  local attackDuration = {contact=0.42, projectile=0.50, status=0.48, drain=0.58}
  local typeColors = {
    [1]={1,.55,.3}, [2]={.72,.87,1}, [3]={.79,.47,.92},
    [4]={.88,.69,.38}, [5]={.73,.65,.49}, [6]={.70,.86,.37},
    [7]={.78,.6,1}, [8]={.77,.85,.93}, [10]={1,.46,.21},
    [11]={.35,.82,1}, [12]={.48,.9,.42}, [13]={1,.89,.28},
    [14]={1,.56,.81}, [15]={.62,.92,1}, [16]={.64,.63,1}, [17]={.68,.56,.74},
  }

  -- One authored motif per Gen 3 move ID, in ROM order (rows of ten).
  local catalog = [[
    punch slash slap comet punch coin flame ice bolt claw
    grip guillotine wind sword slash gust wing whirlwind flight bind
    slam vine stomp doubleKick kick jumpKick roll dust head horn
    furyHorn drill impact body wrap dash thrash edge tail poison
    twineedle missile stare bite sound roar song supersonic sonicboom snare
    acid ember flame mist water pump wave ice blizzard psybeam
    bubble aurora beam beak drillPeck submission lowKick counter toss strength
    drain megaDrain seed growth leaf solar powder stunPowder sleepPowder petal
    thread dragon flameSpin shock bolt thunderWave thunder rock quake fissure
    dig toxic confusion psychic sleep meditate agility speed rage teleport
    shadow mimic screech split restore harden shrink smoke confuseRay withdraw
    curl barrier lightScreen haze reflect focus bide metronome mirror burst
    egg tongue smog sludge bone fireBlast waterfall clamp star skull
    spike constrict amnesia kinesis softboiled highKick glare dreamDrain poisonGas barrage
    leechDrain kiss skyAttack transform smallBubble dizzyPunch spore flash psywave splash
    acidArmor hammer explosion furyClaw boomerang rest rockSlide hyperFang sharpen conversion
    triAttack superFang slash substitute struggle sketch tripleKick thief web mindReader
    nightmare flameWheel snore curse flail conversionTwo aeroblast cotton reversal spite
    powderSnow guard machPunch scaryFace faintAttack sweetKiss drum sludgeBomb mudSlap octazooka
    spikes zapCannon foresight destinyBond perishSong icyWind detect boneRush lockOn outrage
    sandstorm gigaDrain endure charm rollout falseSwipe swagger milk spark furyCutter
    steelWing meanLook attract sleepTalk healBell return gift frustration safeguard painSplit
    sacredFire magnitude dynamicPunch megahorn dragonBreath baton encore pursuit spin sweetScent
    ironTail metalClaw vitalThrow morningSun synthesis moonlight hiddenPower crossChop twister rain
    sun crunch mirrorCoat psychUp extremeSpeed ancientPower shadowBall futureSight rockSmash whirlpool
    beatUp fakeOut uproar stockpile spitUp swallow heatWave hail torment flatter
    willOWisp memento facade focusPunch smellingSalt followMe naturePower charge taunt helpingHand
    trick rolePlay wish assist ingrain superpower magicCoat recycle revenge brickBreak
    yawn knockOff endeavor eruption skillSwap imprison refresh grudge snatch secretPower
    dive armThrust camouflage tailGlow lusterPurge mistBall featherDance teeterDance blazeKick mudSport
    iceBall needleArm slackOff hyperVoice poisonFang crushClaw blastBurn hydroCannon meteorMash astonish
    weatherBall aromatherapy fakeTears airCutter overheat odorSleuth rockTomb silverWind metalSound grassWhistle
    tickle cosmicPower waterSpout signalBeam shadowPunch extrasensory skyUppercut sandTomb sheerCold muddyWater
    bulletSeed aerialAce icicleSpear ironDefense block howl dragonClaw frenzyPlant bulkUp bounce
    mudShot poisonTail covet voltTackle magicalLeaf waterSport calmMind leafBlade dragonDance rockBlast
    shockWave waterPulse doomDesire psychoBoost
  ]]
  local visualFamilies = {
    slash="guillotine sword claw furyClaw sharpen falseSwipe furyCutter metalClaw crossChop crushClaw aerialAce dragonClaw leafBlade airCutter",
    impact="comet slap slam stomp doubleKick jumpKick lowKick highKick tripleKick machPunch dynamicPunch focusPunch armThrust meteorMash skyUppercut skull head horn furyHorn megahorn submission toss body edge dash thrash flail struggle beatUp fakeOut pursuit kick punch skyAttack bounce",
    bite="fang teeth hyperFang superFang crunch poisonFang grip clamp",
    bolt="shock thunderWave thunder zapCannon spark charge voltTackle shockWave",
    flame="ember flameSpin fireBlast flameWheel sacredFire heatWave willOWisp eruption blazeKick blastBurn overheat dragonBreath",
    ice="blizzard powderSnow icyWind hail iceBall sheerCold icicleSpear",
    water="pump waterfall octazooka dive hydroCannon waterSpout waterSport muddyWater waterPulse rain",
    wave="whirlwind whirlpool",
    bubble="smallBubble",
    leaf="petal featherDance magicalLeaf frenzyPlant synthesis",
    seed="bulletSeed",
    beam="psybeam aurora solar sonicboom aeroblast triAttack signalBeam lusterPurge doomDesire hiddenPower secretPower",
    psychic="confusion meditate mindReader kinesis psywave psychUp futureSight cosmicPower extrasensory psychoBoost",
    sound="roar song supersonic screech snore perishSong healBell encore uproar hyperVoice metalSound grassWhistle howl",
    wind="gust wing flight icyWind twister silverWind",
    rock="bone boomerang rockSlide boneRush mudSlap rollout ancientPower rockSmash rockTomb mudShot rockBlast",
    quake="fissure magnitude sandTomb dig",
    poison="acid toxic sludge poisonGas sludgeBomb poisonTail",
    powder="stunPowder sleepPowder cotton spore",
    drain="megaDrain dreamDrain leechDrain gigaDrain",
    barrier="harden withdraw curl lightScreen haze reflect acidArmor substitute detect endure safeguard mirrorCoat magicCoat ironDefense block protect",
    restore="softboiled milk healBell morningSun moonlight swallow slackOff aromatherapy refresh",
    sleep="nightmare yawn rest",
    shadow="curse spite faintAttack shadowBall grudge shadowPunch",
    speed="agility extremeSpeed spin teleport",
    star="flash confuseRay focus tailGlow",
    thread="bind wrap snare constrict web",
    burst="explosion",
    seed="bulletSeed ingrain",
  }
  local familyByMotif = {}
  for family, members in pairs(visualFamilies) do
    for motif in members:gmatch("%S+") do familyByMotif[motif]=family end
  end
  local strikes={slap=3,comet=4,doubleKick=2,tripleKick=3,furyHorn=4,missile=4,
    twineedle=2,spike=4,barrage=4,furyClaw=4,boomerang=2,boneRush=3,
    beatUp=4,armThrust=4,bulletSeed=5,icicleSpear=4,rockBlast=5}
  local moveVisuals = {}
  for motif in catalog:gmatch("%S+") do
    local id = #moveVisuals+1
    moveVisuals[id]={motif=familyByMotif[motif] or motif,id=id,strikes=strikes[motif]}
  end

  local function moveVisual(id, style)
    return moveVisuals[id] or {motif=style,id=id}
  end

  local function attackPose()
    if not (moveId and moveId>0 and moveBattle==Battle._st and moveVM
        and moveVM==Anim.vm() and (moveVM.active or moveTiming.soundDuration)) then return end
    local style = moveStyles[moveId]
    if not style and moveData and (tonumber(moveData.effect)==3 or tonumber(moveData.effect)==8) then
      style="drain"
    end
    if not style then
      if moveData and (tonumber(moveData.flags) or 0)%2==1 then style="contact"
      elseif moveData and tonumber(moveData.power)==0 and tonumber(moveData.target)~=0 then style="status"
      elseif moveData and tonumber(moveData.power)==0 and (tonumber(moveData.effect) or 0)~=0 then style="status"
      else style="projectile" end
    end
    local progress = effectProgress(moveTiming,attackDuration[style],love.timer.getTime())
    moveTiming.lastProgress=progress
    local color = typeColors[moveData and tonumber(moveData.type)] or {1,.82,.46}
    if moveId==55 then color=typeColors[11] end
    if progress < 1 then
      return moveVM:attackerSide(), math.max(0,progress), style, color,
        moveData and tonumber(moveData.target)==16, moveVisual(moveId,style)
    end
  end

  local function drawAttack(style, color, x, y, progress, visual, direction, vertical)
    local g = love.graphics
    g.push("all")
    local motif=visual and visual.motif or style
    local id=visual and visual.id or 0
    local sign=direction and direction~=0 and direction or 1
    if id==40 then
      g.translate(x,y)
      g.rotate(math.atan2(vertical or 0,direction or 1))
      g.setColor(.32,.08,.42,1)
      g.polygon("fill",-6,-2,1,-2.5,6,0,1,2.5,-6,2)
      g.setColor(.88,.48,1,1)
      g.polygon("fill",-4,-1,1,-1.5,6,0,1,.4)
    elseif id==81 then
      local span=32
      local dx,dy=(direction or 1)*span,(vertical or 0)*span
      local extension=math.min(1,progress/0.75)
      if visual.miss then extension=extension*.85 end
      local points={}
      for i=0,8 do
        local u=extension*i/8
        points[#points+1]=x+dx*(u-.5)
        points[#points+1]=y+dy*(u-.5)+math.sin(math.pi*u)*3
      end
      g.setColor(.43,.40,.48,1)
      g.setLineWidth(2)
      g.line(points)
      g.setColor(1,.98,.89,1)
      g.setLineWidth(1)
      g.line(points)
    elseif style=="drain" then
      g.setColor(.63,1,.48,1-progress*.55)
      for i=0,3 do
        local angle=i*math.pi/2+progress*10
        local radius=3+(1-progress)*5
        g.circle("fill",x+math.cos(angle)*radius,y+math.sin(angle)*radius,1.7)
      end
    elseif style=="statUp" or style=="statDown" then
      local up=style=="statUp"
      local dy=up and -1 or 1
      if up then g.setColor(.98,.68,.27,1-progress*.7)
      else g.setColor(.38,.69,1,1-progress*.7) end
      for i=-1,1 do
        local ax,ay=x+i*6,y+dy*progress*12+math.abs(i)*3
        g.line(ax-2.5,ay-dy*3,ax,ay,ax+2.5,ay-dy*3)
        g.line(ax,ay-dy*5,ax,ay)
      end
    elseif id~=33 and id~=45 and id~=55 and motif~=style then
      local strikes=visual and visual.strikes
      if strikes then progress=progress*strikes%1 end
      local alpha=math.min(1,(1-progress)*5)
      local spread=5+progress*6
      g.setColor(color[1],color[2],color[3],alpha)
      if motif=="punch" or motif=="slap" or motif=="kick" or motif=="head"
          or motif=="horn" or motif=="beak" or motif=="fang" or motif=="teeth" or motif=="impact" then
        local reach = motif=="kick" and 8 or motif=="horn" and 10 or 5
        local height = motif=="punch" and 4 or motif=="slap" and 6 or 2
        g.polygon("fill",x-reach*sign,y+height,x+reach*sign,y-height,x+reach*sign,y+height)
        g.circle("line",x,y,spread)
      elseif motif=="restore" or motif=="heal" or motif=="wish" or motif=="milk"
          or motif=="rest" or motif=="refresh" then
        for i=-1,1 do
          local px,py=x+i*5,y-progress*10+math.abs(i)*3
          g.line(px-2,py,px+2,py)
          g.line(px,py-2,px,py+2)
        end
      elseif motif=="barrier" or motif=="guard" or motif=="armor" or motif=="shell"
          or motif=="mirror" or motif=="coat" then
        g.polygon("line",x,y-spread,x+spread,y-2,x+spread*.65,y+5,x,y+8,x-spread*.65,y+5,x-spread,y-2)
        g.line(x-spread*.45,y+2,x+spread*.35,y-4)
      elseif motif=="slash" or motif=="bite" or motif=="speed" or motif=="claw" then
        local count=motif=="bite" and 2 or 3
        for i=1,count do
          local d=(i-(count+1)/2)*4
          g.line(x+d-4*sign,y+5,x+d+4*sign,y-5)
        end
      elseif motif=="bolt" then
        g.line(x-6*sign,y-6,x-2*sign,y-1,x-4*sign,y+1,x+1*sign,y+2,x+5*sign,y+7)
      elseif motif=="beam" or motif=="vine" or motif=="thread" then
        local width=motif=="beam" and 3 or 1
        g.setLineWidth(width)
        g.line(x-sign*(8+progress*8),y+3,x,y-2,x+sign*5,y)
      elseif motif=="wave" or motif=="wind" or motif=="quake" or motif=="sound"
          or motif=="psychic" or motif=="sleep" then
        for i=0,2 do
          g.ellipse("line",x,y+i*2,spread+i*3,2+progress*4+i)
        end
      else
        local count=3+id%4
        for i=1,count do
          local angle=i*math.pi*2/count+progress*(2+id%3)
          local radius=spread*(0.6+i%3*0.2)
          local px,py=x+math.cos(angle)*radius,y+math.sin(angle)*radius*0.7
          if motif=="rock" or motif=="ice" or motif=="leaf" or motif=="star" then
            local size=1.5+(id+i)%3*.55
            g.polygon("fill",px-size,py,px,py-size*1.4,px+size,py,px,py+size)
          elseif motif=="flame" then
            g.polygon("fill",px-2,py+2,px+2,py+2,px+sign*2,py-4)
          else
            local mode=motif=="bubble" and "line" or "fill"
            g.circle(mode,px,py,1.3+(id+i)%3*.65)
          end
        end
      end
    elseif style=="projectile" then
      g.setColor(color[1],color[2],color[3],1)
      g.circle("fill",x,y,3)
      g.setColor(0.85,0.98,1,1)
      g.circle("fill",x-1,y-1,1.3)
      g.setColor(color[1],color[2],color[3],0.7)
      g.circle("fill",x-4,y+2,1.2)
    elseif style=="status" then
      for i=0,2 do
        local phase = progress*1.35-i*0.17
        if phase>=0 and phase<1 then
          g.setColor(color[1],color[2],color[3],(1-phase)*0.85)
          g.ellipse("line",x,y,3+phase*12,2+phase*7)
        end
      end
    else
      g.setColor(1,0.87,0.46,math.max(0,1-math.abs(progress-0.52)*6))
      for i=0,3 do
        local angle = i*math.pi/2+math.pi/4
        local dx,dy=math.cos(angle),math.sin(angle)
        g.line(x+dx*3,y+dy*3,x+dx*8,y+dy*8)
      end
    end
    g.pop()
  end

  local function fieldActors(layout)
    local actors = {}
    local st = Battle._st
    local attacking, progress, style, color, selfTarget, visual = attackPose()
    local missed = moveMiss
    for i,side in ipairs({"player","enemy"}) do
      local battler = st[side]
      local species = battler and (battler.species or battler.mon and Pokemon.speciesOf(battler.mon))
      local pres = Anim.present(side)
      local ok,sprite = false,nil
      if species then ok,sprite=pcall(art,species) end
      if ok and sprite and pres and pres.visible~=false and not pres.blinkHidden
          and not pres.battlerInvisible and not pres.invisible
          and not pres.substitute and (battler.hp or 1)>0 then
        local distance = i == 1 and 1 or 3
        local x,y=layout.x+distance*layout.dx,layout.y+distance*layout.dy
        local facing=i==1 and layout.facing or layout.opposite
        local renderer={}
        local size = 0.55
        -- Raise the pose within its billboard and keep the ground anchor
        -- on the tile, especially where grass covers the lower rows.
        local poseLift = Collision.isGrass(x,y) and 7 or 3
        function renderer:drawSize()
          return sprite.renderer.frameWidth + 24, sprite.renderer.frameHeight + 16, size
        end
        function renderer:draw(px,py,camX,camY)
          sprite.renderer.pmdTicks=poseTicks(side)
          if Pipelines.worldPipeline() ~= "papermon:hd" then
            return sprite.renderer:draw(px,py-poseLift,camX,camY,facing)
          end
          local pose = sprite.renderer:getPoseGeometry(facing)
          local key = pose.y*sprite.image:getWidth()+pose.x
          local g = love.graphics
          if not sprite.quads[key] then
            sprite.quads[key] = g.newQuad(pose.x,pose.y,pose.width,pose.height,sprite.image:getDimensions())
          end
          g.setColor(1,1,1,1)
          g.draw(papermonImage(sprite),sprite.quads[key],px-camX+8,py-camY+16,
            0,1,1,pose.anchorX,pose.anchorY+poseLift)
        end
        local px,py=x*16,y*16
        if attacking==side and style=="contact" and not selfTarget then
          local direction=side=="player" and 1 or -1
          local reach=math.sin(math.pi*progress)*(missed and 8 or 18)
          px,py=px+layout.dx*direction*reach,py+layout.dy*direction*reach
        end
        actors[#actors+1]={kind="gen3_field_battles",side=side,x=px,y=py,
          sortY=py+0.5,i=96000+i,facing=facing,
          elevation=Collision.elevationAt(x,y),renderer=renderer}
      end
    end
    if generalEffect and generalEffect.battle==st then
      local timing=generalEffect.timing
      local fraction=effectProgress(timing,0.58,love.timer.getTime())
      timing.lastProgress=fraction
      if fraction<1 then
        attacking,style,progress,selfTarget=generalEffect.side,generalEffect.style,fraction,true
        missed=false
        visual=nil
      else generalEffect=nil end
    end
    if attacking and (style~="contact" or not missed and progress>0.36 and progress<0.68) then
      local from=attacking=="player" and 1 or 3
      local target=selfTarget and from or 4-from
      local distance=target
      local special=visual and visual.id
      if special==40 then
        distance=from+(target-from)*progress*(missed and .85 or 1)
      elseif special==81 then
        distance=(from+target)/2
      elseif style=="drain" then
        distance=missed and from or (4-from)+(2*from-4)*progress
      elseif style=="projectile" then
        local reach = missed and 0.85 or 1
        distance=from+(target-from)*progress*reach
      elseif style=="status" and missed then
        distance=from
      end
      local x=(layout.x+layout.dx*distance)*16
      local y=(layout.y+layout.dy*distance)*16
      local renderer={}
      function renderer:drawSize() return 48,48,1 end
      function renderer:draw(px,py,camX,camY)
        local lift=style=="projectile" and 8+18*progress*(1-progress) or 9
        local effectVisual = special==81 and {id=81,miss=missed} or visual
        drawAttack(style,color,px-camX+8,py-camY+16-lift,progress,effectVisual,
          attacking=="player" and layout.dx or -layout.dx,
          attacking=="player" and layout.dy or -layout.dy)
      end
      actors[#actors+1]={kind="gen3_field_battles",effect=true,x=x,y=y,
        sortY=y+1,i=96200,facing=layout.facing,renderer=renderer}
    end
    local stage = Anim.stage()
    local function addBall(ball, capture, opponent)
      if not (ball and ball.visible and ball.x) then return end
      local from = capture and 32 or ball._sx or 48
      local target = capture and 176 or ball._tx or 72
      if target == from then return end
      local progress = math.max(0, math.min(1, (ball.x - from)/(target - from)))
      if opponent then
        local now = love.timer.getTime()
        local started = opponentThrows[ball]
        if not started then
          started = now
          opponentThrows[ball] = started
        end
        progress = (ball.frame or 0) > 0 and 1 or math.min(1,(now-started)/(15/60))
      end
      local distance = opponent and (4-progress) or progress * (capture and 3 or 1)
      local x = (layout.x+distance*layout.dx)*16
      local y = (layout.y+distance*layout.dy)*16
      local lift = 7 + 48*progress*(1-progress)
      if capture and progress>0.97 then
        lift = 3 + math.max(0,24-(ball.y or 24))*0.5
      end
      local renderer={}
      function renderer:drawSize() return 40,48,1 end
      function renderer:draw(px,py,camX,camY)
        local image,quad=Ui.ballQuad(ball.ballId,math.max(0,math.min(2,ball.frame or 0)))
        if not image then return end
        local g=love.graphics
        local shade=1-(ball.darken or 0)*0.85
        g.setColor(shade,shade,shade,ball.alpha or 1)
        local rotation = opponent and progress<1 and progress*math.pi*4 or ball.rot or 0
        g.draw(image,quad,px-camX+8,py-camY+16-lift,rotation,0.65,0.65,8,8)
        g.setColor(1,1,1,1)
      end
      actors[#actors+1]={kind="gen3_field_battles",ball=true,x=x,y=y,sortY=y+1,
        i=96100+#actors,facing=layout.facing,renderer=renderer,
        elevation=Collision.elevationAt(math.floor(x/16+0.5),math.floor(y/16+0.5))}
    end
    if stage then
      local opening=stage.balls and (stage.balls[0] or stage.balls.player)
      if not opening and Battle._phase=="intro" and stage.ball and stage.ball.side=="player" then
        opening=stage.ball
      end
      addBall(opening,false)
      if not st.wild then
        local opponentBall = stage.balls and (stage.balls[1] or stage.balls.enemy)
        if not opponentBall and stage.ball and stage.ball.side=="enemy" then
          opponentBall = stage.ball
        end
        if opponentBall and opponentBall.visible then
          addBall(opponentBall,false,true)
        elseif opponentBall then
          opponentThrows[opponentBall] = nil
        end
      end
      if st.wild and Battle._phase~="intro" and stage.ball and stage.ball.side=="enemy" then
        addBall(stage.ball,true)
      end
    end
    levelEffect(layout,st,actors)
    return actors
  end

  local nativeDraw, nativePresent = Battle.draw, Display.present
  local function supported(game)
    local st = Battle._st
    return Battle.isActive() and game and st and (st.wild or st.trainerId ~= nil)
      and not st.double and not st.safari and not st.link and not st.pokedude
      and not st.facility and not Ui._caughtDexScene
  end

  local function drawOverlay(game, w, h, placed)
    local drawBackground, drawPortrait = Background.draw, Ui.sidePic
    local trainerBack, trainerFront = TrainerPic.back, TrainerPic.front
    local function hideTrainer() end
    TrainerPic.back, TrainerPic.front = hideTrainer, hideTrainer
    Background.draw = function() return true end
    Ui.sidePic = function(back, ignore, species, ...)
      if placed[back and "player" or "enemy"] then
        if not cache.blank then cache.blank={image=love.graphics.newCanvas(64,64)} end
        return cache.blank
      end
      local ok, frame = pcall(portrait, species, back)
      if ok and frame then return frame end
      return drawPortrait(back, ignore, species, ...)
    end
    local stage, drawBall = Anim.stage, BallOpen.draw
    if Battle._phase=="intro" or placed.ball then
      Anim.stage=function(...)
        local current=stage(...)
        if not current then return end
        local visible={}
        for key,value in pairs(current) do
          if key~="ball" and key~="balls" then visible[key]=value end
        end
        return visible
      end
      BallOpen.draw=hideTrainer
    end
    -- Skip the battle-screen effects without interrupting the move VM.
    -- The VM still drives turn timing and completion callbacks.
    local drawParticles,beginScreenEffect=Anim.drawParticles,Anim.beginScreenEffect
    local bgAffine,bgBlend=Anim._bgPalAffine,Anim._bgBlend
    Anim.drawParticles,Anim.beginScreenEffect=hideTrainer,hideTrainer
    Anim._bgPalAffine,Anim._bgBlend=nil,nil
    local opacity = opacityLevels[mod.options:get("battle_menu_opacity")] or opacityLevels.medium
    local backgrounds = {}
    if opacity < 1 then
      for _, name in ipairs({"drawPanel", "drawMenuFrames", "drawPlayerBox", "drawEnemyBox"}) do
        backgrounds[name] = BattleChrome[name]
        BattleChrome[name] = translucent(backgrounds[name], opacity)
      end
    end
    local Healthbox = require("src.core.game3.battle.healthbox")
    local drawHealthbox = Healthbox.draw
    if opacity < 1 and drawHealthbox then
      Healthbox.draw = function(...)
        local g = love.graphics
        local rectangle, drawTile = g.rectangle, BattleChrome.drawElementTile
        g.rectangle = function(mode, x, y, width, height, ...)
          local r, green, b, alpha = g.getColor()
          -- The native healthbox repaints cream patches over its backdrop.
          -- The translucent box already supplies that background.
          if mode=="fill" and alpha==1 and r>0.98 and green>0.98
              and math.abs(b-222/255)<0.02 then return end
          return rectangle(mode,x,y,width,height,...)
        end
        BattleChrome.drawElementTile = function(tile,x,y,healthboxPal,...)
          if tile==43 and healthboxPal then return end
          return drawTile(tile,x,y,healthboxPal,...)
        end
        local ok, err = pcall(drawHealthbox,...)
        g.rectangle, BattleChrome.drawElementTile = rectangle, drawTile
        if not ok then error(err,0) end
      end
    end
    local drawStreaks = LevelUpStreaks.draw
    LevelUpStreaks.draw = hideTrainer
    local ok, result = pcall(nativeDraw, game, w, h)
    LevelUpStreaks.draw = drawStreaks
    Healthbox.draw = drawHealthbox
    for name, draw in pairs(backgrounds) do BattleChrome[name] = draw end
    Anim.drawParticles,Anim.beginScreenEffect=drawParticles,beginScreenEffect
    Anim._bgPalAffine,Anim._bgBlend=bgAffine,bgBlend
    Anim.stage, BallOpen.draw = stage, drawBall
    Background.draw, Ui.sidePic = drawBackground, drawPortrait
    TrainerPic.back, TrainerPic.front = trainerBack, trainerFront
    if not ok then error(result, 0) end
    return result
  end

  local function present(game, ...)
    if not supported(game) or Display.planesBroken then return nativePresent(game, ...) end

    local weather = require("src.core.game3.weather")
    local isWeatherSuspended = weather.isSuspended
    local isActive, endWorldPass = Battle.isActive, Renderer.endWorldPass
    local wild = Encounters._hoennWildOverworld
    local saved = {}
    local function hide() end
    for _, key in ipairs({"draw","drawVoxel","collectPapermon"}) do
      if wild and wild[key] then saved[key], wild[key] = wild[key], hide end
    end

    local pipeline = Pipelines.worldPipeline()
    local layout = (not pipeline or pipeline=="papermon:hd") and formation(game)
    local actors = layout and fieldActors(layout)
    if actors and #actors==0 and not layout.opponent then layout=nil end
    local placed = {}
    local oldFront,oldCollect=Effects.drawFront,Effects.collectActors
    local oldX,oldY,oldPX,oldPY,oldFacing=Player.cellX,Player.cellY,Player.px,Player.py,Player.facing
    local opponent=layout and layout.opponent
    local opponentX,opponentY,opponentPX,opponentPY,opponentFacing
    if opponent then
      opponentX,opponentY,opponentPX,opponentPY,opponentFacing =
        opponent.cellX,opponent.cellY,opponent.px,opponent.py,opponent.facing
    end
    local session = require("src.core.game3.runtime").getSession()
    local sessionX,sessionY
    if session then sessionX,sessionY=session.x,session.y end
    local function restorePosition()
      if layout then
        Player.cellX,Player.cellY,Player.px,Player.py=oldX,oldY,oldPX,oldPY
        Player.facing=oldFacing
        if opponent then
          opponent.cellX,opponent.cellY,opponent.px,opponent.py,opponent.facing =
            opponentX,opponentY,opponentPX,opponentPY,opponentFacing
        end
        if session then session.x,session.y,session.facing=sessionX,sessionY,oldFacing end
      end
    end
    if layout then
      Player.cellX,Player.cellY=layout.x,layout.y
      Player.px,Player.py=layout.x*16,layout.y*16
      Player.facing=layout.facing
      if opponent then
        opponent.cellX,opponent.cellY=layout.x+4*layout.dx,layout.y+4*layout.dy
        opponent.px,opponent.py=opponent.cellX*16,opponent.cellY*16
        opponent.facing=layout.opposite
      end
      Effects.collectActors=function(list,...)
        local result=oldCollect(list,...)
        if list and Pipelines.worldPipeline()=="papermon:hd" then
          for _,actor in ipairs(actors) do
            list[#list+1]=actor
            if actor.ball then placed.ball=true elseif actor.side then placed[actor.side]=true end
          end
        end
        return result
      end
      Effects.drawFront=function(camX,camY,...)
        oldFront(camX,camY,...)
        if not Pipelines.worldPipeline() then
          for _,actor in ipairs(actors) do
            local g=love.graphics
            local cameraX,cameraY=camX or 0,camY or 0
            local footX,footY=actor.x-cameraX+8,actor.y-cameraY+16
            local _,_,scale=actor.renderer:drawSize()
            g.push()
            g.translate(footX,footY)
            g.scale(scale,scale)
            g.translate(-footX,-footY)
            actor.renderer:draw(actor.x,actor.y,cameraX,cameraY)
            g.pop()
            if actor.ball then placed.ball=true elseif actor.side then placed[actor.side]=true end
          end
        end
      end
    end

    -- Display's first battle check selects its normal field composition.
    -- Restore the real state immediately for the world and UI callbacks.
    Battle.isActive = function(...)
      Battle.isActive = isActive
      return false
    end
    -- The battle update suspends field weather. Draw its existing state
    -- during the map pass, without changing simulation or battle weather.
    weather.isSuspended = function() return false end
    Renderer.endWorldPass = function(self, ...)
      endWorldPass(self, ...)
      weather.isSuspended = isWeatherSuspended
      restorePosition()
      local g = love.graphics
      g.push("all")
      g.origin()
      local previousLayer = Oam.setLayer("ui")
      local ok, err = pcall(drawOverlay, game, Display.W, Display.H, placed)
      Oam.setLayer(previousLayer)
      g.pop()
      if not ok then error(err, 0) end
    end
    local ok, result = pcall(nativePresent, game, ...)
    weather.isSuspended = isWeatherSuspended
    restorePosition()
    Effects.drawFront,Effects.collectActors=oldFront,oldCollect
    Battle.isActive, Renderer.endWorldPass = isActive, endWorldPass
    for key, method in pairs(saved) do wild[key] = method end
    if not ok then error(result, 0) end
    return result
  end

  Display.present = present
  mod.events:on("session.ending", function()
    if Display.present == present then Display.present = nativePresent end
    if Audio.playSe == trackSound then Audio.playSe = playSe end
    if Anim.launchMove == trackMove then Anim.launchMove = launchMove end
    if Anim.launchGeneral == trackGeneral then Anim.launchGeneral = launchGeneral end
    generalEffect=nil
    cache = {}
  end)
end
