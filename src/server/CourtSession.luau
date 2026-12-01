-- The existing authoritative court simulation, instantiated once per independent session.
local CourtSession={}
local INTRO_DURATION=8
function CourtSession.new(context)
local Players=game:GetService("Players")
local ReplicatedStorage=game:GetService("ReplicatedStorage")
local RunService=game:GetService("RunService")
local HEIGHT=context.height
local courtRoot=context.root
local Lobby=require(script.Parent:WaitForChild("Lobby"))
local Spectator=require(script.Parent:WaitForChild("Spectator"))
local CourtEnvironments=require(script.Parent:WaitForChild("CourtEnvironments"))
local environments=CourtEnvironments.new(courtRoot,HEIGHT,context.id==0)
if context.track then context.track(function() environments:destroy() end) end
local users={}
-- Each court owns its reward run; the persistent profile service is shared.
local matchRewards=context.progression and require(script.Parent:WaitForChild("MatchRewards")).new(context.progression)
local connections,playerConnections={},{}
local stopped=false
local replacementPaused=false
local function connect(signal,callback)
 local connection=signal:Connect(callback)
 table.insert(connections,connection)
 if context.track then context.track(function() connection:Disconnect() end) end
 return connection
end
local function playerConnect(player,signal,callback)
 playerConnections[player]=playerConnections[player] or {}
 local connection=signal:Connect(callback)
 table.insert(playerConnections[player],connection)
end
local folder=context.network
local function remote(name)
 local event=folder:WaitForChild(name)
 return {
  OnServerEvent={Connect=function(_,callback)
   return event.OnServerEvent:Connect(function(player,...)
    if not stopped and users[player] then callback(player,...) end
   end)
  end},
  FireClient=function(_,player,...)
   if not stopped and users[player] and player.Parent==Players then
    if name=="Feedback" then
     local message,kind=...
     event:FireClient(player,message,kind,player:GetAttribute("MatchSessionId"))
    else event:FireClient(player,...) end
   end
  end,
  FireAllClients=function(_,...)
   for player in pairs(users) do
    if player.Parent==Players then
     if name=="Feedback" then
      local message,kind=...
      event:FireClient(player,message,kind,player:GetAttribute("MatchSessionId"))
     else event:FireClient(player,...) end
    end
   end
  end,
 }
end
local input,state,feedback=remote("Input"),remote("State"),remote("Feedback")
local session=remote("Session")
local MatchSetup=require(script.Parent:WaitForChild("MatchSetup"))
local courtModifier="None"
local introReadyRemote=remote("IntroReady")
local powerupRemote=remote("Powerup")
local Powerups=require(script.Parent:WaitForChild("Powerups"))
local ArcadeDeck=require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("ArcadeDeck"))
local arcade=require(script.Parent:WaitForChild("ArcadePowers")).new(nil,HEIGHT)
arcade:reset()
local arcadeRemote=remote("Arcade")
local loadoutRemote=remote("ArcadeLoadout")
local loadoutPending=false
local loadoutSerial=0
local loadoutDeadline
local courtVariant=nil
local draft=nil
local draftSerial=0
local draftDue=false
local rallies=0
local powerupRandom=Random.new()
local courtMode=nil
local PracticeSession=require(script.Parent:WaitForChild("PracticeSession"))
local practice=PracticeSession.new()
local practiceRemote=remote("Practice")
local practiceRoots={}
local practiceServeSerial=0
local function practicePaused()
 return replacementPaused or (courtMode=="Practice" and practice.paused)
end
local function freezePracticePlayer(p)
 local c=p.Character
 local r=c and c:FindFirstChild("HumanoidRootPart")
 local h=c and c:FindFirstChildOfClass("Humanoid")
 if r and h then
  if not practiceRoots[r] then
   practiceRoots[r]={anchored=r.Anchored,humanoid=h,jumpPower=h.JumpPower,jumpHeight=h.JumpHeight}
  end
  r.Anchored=true; r.AssemblyLinearVelocity=Vector3.zero; r.AssemblyAngularVelocity=Vector3.zero
  h.WalkSpeed=0; h.JumpPower=0; h.JumpHeight=0
 end
 p:SetAttribute("PracticePaused",true)
end
local function releasePracticePlayers()
 for r,saved in pairs(practiceRoots) do
  if r.Parent then r.Anchored=saved.anchored; r.AssemblyLinearVelocity=Vector3.zero end
  if saved.humanoid.Parent then
   saved.humanoid.JumpPower=saved.jumpPower; saved.humanoid.JumpHeight=saved.jumpHeight
  end
 end
 table.clear(practiceRoots)
 for p in pairs(users) do p:SetAttribute("PracticePaused",false) end
end
local Maps=require(script.Parent:WaitForChild("MapCatalog"))
local FLOOR,GRAVITY,BASE_SPEED=(181.7+HEIGHT),Maps.BallGravity,56
local environmentGravityScale=1
local WALK_SPEED,SLOWED_SPEED=18,10
local rulesModule=script.Parent:WaitForChild("MatchRules")
local Rules=require(rulesModule).withHeight(HEIGHT)
local function clearEnvironmentGravity(player)
 player:SetAttribute("CourtGravityScale",nil)
 local root=player.Character and player.Character:FindFirstChild("HumanoidRootPart")
 if not root then return end
 for _,name in ipairs({"EnvironmentGravity","EnvironmentGravityAttachment"}) do
  local item=root:FindFirstChild(name); if item then item:Destroy() end
 end
end
local function applyEnvironmentGravity(player,root,factor)
 if factor==1 or users[player].side==0 then clearEnvironmentGravity(player); return end
 player:SetAttribute("CourtGravityScale",factor)
 local force=root:FindFirstChild("EnvironmentGravity")
 if not force then
  local attachment=Instance.new("Attachment"); attachment.Name="EnvironmentGravityAttachment"; attachment.Parent=root
  force=Instance.new("VectorForce"); force.Name="EnvironmentGravity"; force.Attachment0=attachment
  force.RelativeTo=Enum.ActuatorRelativeTo.World; force.ApplyAtCenterOfMass=true; force.Parent=root
 end
 force.Force=Vector3.new(0,root.AssemblyMass*workspace.Gravity*(1-factor),0)
end
local rotation=require(script.Parent:WaitForChild("ServeRotation")).new()
local score=rotation.score
local Comeback=require(script.Parent:WaitForChild("Comeback"))
local comeback=Comeback.new()
local joinSerial=0
local lastHitter={}
local ball={p=Vector3.new(0,(187+HEIGHT),-28),v=Vector3.zero,g=GRAVITY,live=false,last=-1,bounces=0,perfects=0,speed=1,bounceAt=-100}
local nextServe=0
local rematch
local rematchSerial=0
local matchIntro=nil
local introSerial=0
local introUntil=0
local introReady={}
local introLoadDeadline=0
local serveDeadline
local servingSide,serveReady,serveX=1,false,10
local serverId,receiverId
ball.shots=0
local banner="Welcome!"
local function resetPowerups()
 draft=nil; draftDue=courtVariant=="Chaos"; rallies=0
 loadoutSerial+=1; loadoutDeadline=nil; loadoutPending=false
 arcade:reset()
 for p,d in pairs(users) do
  loadoutRemote:FireClient(p,{kind="close"})
  if courtVariant=="Arcade" and d.side~=0 and not ArcadeDeck.validate(d.arcadeDeck) then loadoutPending=true end
  d.powerups={}; d.powerupNames={}; d.powerupPulses={}; d.powerupActive={}; d.powerupMatch={}; d.powerupRally=Powerups.newRally()
  p:SetAttribute("PowerupDraftOpen",false)
  p:SetAttribute("SlowFallEnabled",false)
  powerupRemote:FireClient(p,{kind="reset"})
 end
end
connect(loadoutRemote.OnServerEvent,function(p,serial,ids)
 local d=users[p]
 if not loadoutPending or not loadoutDeadline or serial~=loadoutSerial or os.clock()>=loadoutDeadline
  or courtVariant~="Arcade" or not d or d.side==0 or d.arcadeDeck then return end
 local deck=ArcadeDeck.validate(ids)
 if not deck then return end
 d.arcadeDeck=deck
 loadoutRemote:FireClient(p,{kind="chosen"})
end)
local function choosePowerup(p,id)
 if practicePaused() then return end
 local offer=draft and draft.offers[p]
 local d=users[p]
 if not d or d.side==0 then return end
 local card,slot
 if courtVariant=="Chaos" then
  card=arcade:chooseChaos(p,offer,id)
 else
  card,slot=arcade:choose(p,offer,id,os.clock())
 end
 if not card then return end
 draft.offers[p]=nil
 powerupRemote:FireClient(p,{kind="chosen",mode=courtVariant,sharedPowers=courtVariant=="Arcade",name=card.name,card=card,slot=slot,stats=courtVariant=="Chaos" and table.clone(arcade:data(p).levels) or d.powerups})
end
connect(powerupRemote.OnServerEvent,function(p,serial,id)
 if draft and serial==draft.id then choosePowerup(p,id) end
end)
local function updateDraft(now)
 if loadoutPending then
  if now<introUntil then return end
  if not loadoutDeadline then
   loadoutDeadline=now+45
   for p,d in pairs(users) do
    if d.side~=0 then
     p:SetAttribute("PowerupDraftOpen",true)
     if not d.arcadeDeck then loadoutRemote:FireClient(p,{kind="open",id=loadoutSerial,endsAt=workspace:GetServerTimeNow()+45}) end
    end
   end
  end
  local waiting=false
  for p,d in pairs(users) do
   if d.side~=0 and not d.arcadeDeck then
    if now>=loadoutDeadline then
     local defaults={}
     for index=1,ArcadeDeck.SIZE do defaults[index]=ArcadeDeck.cards[index].id end
     d.arcadeDeck=ArcadeDeck.validate(defaults)
    else waiting=true end
   end
  end
  if waiting then return end
  loadoutPending=false; loadoutDeadline=nil; nextServe=now+1
  for p,d in pairs(users) do
   if d.side~=0 then p:SetAttribute("PowerupDraftOpen",false); loadoutRemote:FireClient(p,{kind="close"}) end
  end
 end
 if draftDue and not draft and not ball.live and now>=introUntil and now>=nextServe then
  local roster={}
  local home,away=false,false
  for p,d in pairs(users) do
   if d.side~=0 then table.insert(roster,p); if d.side==1 then home=true else away=true end end
  end
  if not home or (not away and courtMode~="Practice") then return end
  table.sort(roster,function(a,b) return a.UserId<b.UserId end)
  local offers,tier={}
  if courtVariant=="Chaos" then
   for index,p in ipairs(roster) do offers[index]=arcade:chaosUpgradeOffer(p) end
  else
   for index,p in ipairs(roster) do offers[index]=arcade:offer(p,users[p].arcadeDeck,now) end
  end
  draftSerial+=1
  draft={id=draftSerial,endsAt=now+Powerups.DURATION,offers={}}
  draftDue=false; serveReady=false; serveDeadline=nil
  for index,p in ipairs(roster) do
   if not offers[index] then continue end
   draft.offers[p]=offers[index]
   users[p].chargeAt=nil; users[p].diveUntil=0
   if p.Character then p.Character:SetAttribute("ShotChargeAt",nil) end
   p:SetAttribute("PowerupDraftOpen",true)
   powerupRemote:FireClient(p,{kind="offer",mode=courtVariant,id=draft.id,sharedPowers=courtVariant=="Arcade",tier=tier,cards=offers[index],endsAt=workspace:GetServerTimeNow()+Powerups.DURATION})
  end
 end
 if draft then
  if now>=draft.endsAt then
   for p,offer in pairs(draft.offers) do choosePowerup(p,offer[1].id) end
  end
  if not next(draft.offers) then
   draft=nil; nextServe=now+1
   for p in pairs(users) do
    p:SetAttribute("PowerupDraftOpen",false)
    powerupRemote:FireClient(p,{kind="close"})
   end
  end
 end
end
local botSlowUntil=0
local botStunUntil=0
local botX,botZ=0,-28
local botRandom=Random.new()
local botShotId,botReactAt,botThinkAt,botSwingAt=nil,0,0,0
local botTarget=Vector3.new(0,0,-28)
local botError=Vector3.zero
local botAttempted=false
local botStride,botMoving=0,false
local world=courtRoot
local powerups=require(script.Parent:WaitForChild("CourtPickups")).new(world,function(player,kind)
 player:SetAttribute("LastCollectedPowerup",kind)
 player:SetAttribute("PowerupsCollected",(player:GetAttribute("PowerupsCollected") or 0)+1)
 feedback:FireAllClients({userId=player.UserId,text="POWERUP COLLECTED / TEST",tone="good"},"playerText")
end)
local partner=require(script.Parent.PracticePartner).new(world)
local bot=partner.model
partner:pose(Vector3.new(botX,181.24+HEIGHT,botZ),0,0,0,1)
local function teamPlayers(side)
 local team={}
 for p,d in pairs(users) do if d.side==side then table.insert(team,p) end end
 table.sort(team,function(a,b)
  if users[a].slot==users[b].slot then return users[a].joined<users[b].joined end
  return users[a].slot<users[b].slot
 end)
 return team
end
local function occupant(side)
 local p=teamPlayers(side)[1]
 if p then return p,users[p] end
end
local function availableSlot(side)
 local occupied={}
 for _,d in pairs(users) do if d.side==side then occupied[d.slot]=true end end
 for slot=1,2 do if not occupied[slot] then return slot end end
end
local function teamName(side)
 local names={}
 for _,p in ipairs(teamPlayers(side)) do table.insert(names,p.DisplayName) end
 return #names>0 and table.concat(names," + ") or (side==-1 and "Practice Partner" or "Waiting for players")
end
local function syncServing()
 servingSide=rotation.side; serverId=rotation.serverId; receiverId=rotation:receiverId(); serveX=rotation:serveX()
end
-- Status belongs to each viewer's current court session, never the lobby.
local function advanceMatchSession(p)
 p:SetAttribute("MatchSessionId",(p:GetAttribute("MatchSessionId") or 0)+1)
end
local function matchStatus(message,kind)
 for p,d in pairs(users) do
  if d.side~=0 or d.mode=="Spectate" then
   feedback:FireClient(p,message,kind,p:GetAttribute("MatchSessionId"))
  end
 end
end
local function teamPortraits(side)
 local result={}
 for _,player in ipairs(teamPlayers(side)) do
  table.insert(result,{userId=player.UserId,name=player.DisplayName})
 end
 if side==-1 and courtMode=="Practice" and #result==0 then
  table.insert(result,{userId=0,name="Practice Partner",bot=true})
 end
 return result
end
local function rosterChanged(elevatorEntry,replaying)
 if matchRewards then matchRewards:begin(users,courtMode) end
 releasePracticePlayers()
 practice:reset(courtMode=="Practice" and practice.difficulty or "Normal")
 comeback=Comeback.new()
 powerups:reset()
 resetPowerups()
 local home,away={},{}
 for _,p in ipairs(teamPlayers(1)) do table.insert(home,p.UserId) end
 for _,p in ipairs(teamPlayers(-1)) do table.insert(away,p.UserId) end
 if courtMode=="Practice" and #home>0 and #away==0 then away={0} end -- Bot service follows singles rules.
 rotation:setTeams(home,away)
 if #home==0 and #away==0 then rotation:reset(); score=rotation.score end
 syncServing()
 ball.live=false; ball.v=Vector3.zero; ball.speed=1; ball.perfects=0
 ball.flightGravity=nil; ball.arcadeGravity=nil; ball.g=GRAVITY
 ball.outLanding=nil; serveReady=false; serveDeadline=nil; nextServe=os.clock()+1
 introUntil=0; matchIntro=nil; introReady={}; introLoadDeadline=0
 local fullRoster=#home+#away==MatchSetup.players[courtMode]
 if #home>0 and #away>0 and (not elevatorEntry or fullRoster) then
  introSerial+=1
  introUntil=os.clock()+INTRO_DURATION
  nextServe=introUntil
  matchIntro={id=introSerial,endsAt=workspace:GetServerTimeNow()+INTRO_DURATION,home=teamPortraits(1),away=teamPortraits(-1),
   variant=courtVariant,environmentTitle=courtRoot:GetAttribute("EnvironmentTitle"),round=1,pointsToWin=11,winBy=2}
  -- Admission prepares the server map. Each client still needs its replicated scene.
  for p,d in pairs(users) do
   if d.side~=0 and (p:GetAttribute("MatchPreparing") or replaying) then
    matchIntro.loading=true
    matchIntro.environment=environments.active
    introUntil=math.huge; nextServe=introUntil; introLoadDeadline=os.clock()+60
    break
   end
  end
 end
 for p,d in pairs(users) do
  d.diveUntil=0; d.divePoseUntil=0; d.volleyPending=false; d.chargeAt=nil
  if p.Character then p.Character:SetAttribute("ShotChargeAt",nil) end
  if introUntil>0 and d.side~=0 and p.Character and p.Character:FindFirstChild("HumanoidRootPart") then
   local primary=p.UserId==(d.side==servingSide and serverId or receiverId)
   local position=Rules.startPosition(d.side,servingSide,serveX,primary)
   p.Character:PivotTo(CFrame.lookAt(position,Vector3.new(position.X,(185+HEIGHT),0)))
   p.Character.HumanoidRootPart.AssemblyLinearVelocity=Vector3.zero
  end
 end
 if introUntil>0 and courtMode=="Practice" then botX=-serveX; botZ=-46 end
 banner="TEAMS UPDATED / PREPARING SERVE"
 matchStatus({title="Teams Updated",fault="Preparing the next serve"},"rallyResult")
end
connect(introReadyRemote.OnServerEvent,function(player,id,character)
 if not matchIntro or not matchIntro.loading or matchIntro.id~=id then return end
 if not users[player] or users[player].side==0 then return end
 if player.Character==character then introReady[player]=character end
end)
local function readyForIntro(player)
 local character=player.Character
 local humanoid=character and character:FindFirstChildOfClass("Humanoid")
 return character~=nil and introReady[player]==character and users[player].spawnedCharacter==character
  and character:FindFirstChild("HumanoidRootPart")~=nil and humanoid~=nil and humanoid.Health>0
end
local function rootOf(p)
 local c=p.Character
 return c and c:FindFirstChild("HumanoidRootPart"), c and c:FindFirstChildOfClass("Humanoid")
end
local function tell(p,text,kind)
 kind=kind or "info"
 local tone=(kind=="perfect" or kind=="slam" or kind=="power") and "good"
  or (kind=="miss" or kind=="fault" or kind=="slow") and "bad" or "neutral"
 feedback:FireAllClients({userId=p.UserId,text=text,tone=tone},"playerText")
 if kind=="fault" then feedback:FireClient(p,text,kind) end
end
local function activatePowerup(p,id,duration)
 local d=users[p]
 if not d or not Powerups.has(d.powerups,id) then return end
 d.powerupPulses=d.powerupPulses or {}
 local now=os.clock()
 local previous=d.powerupPulses[id] or 0
 d.powerupPulses[id]=now+(duration or 0.85)
 if previous>now then return end
 local tier=1
 for _,card in ipairs(Powerups.catalog) do if card.id==id then tier=card.tier; break end end
 feedback:FireAllClients({userId=p.UserId,id=id,tier=tier},"powerupFX")
end
local function landing()
 if not ball.live then return ball.p,0 end
 local h=math.max(0,ball.p.Y-FLOOR)
 local gravity=ball.flightGravity or GRAVITY
 local t=Rules.ballLandingTime(h,ball.v.Y,gravity,ball.lob,ball.bounces>0)
 if ball.offensive then
  if ball.p.Z*ball.last<=0 then
   t=Rules.ballLandingTime(h,ball.v.Y,gravity*1.8,ball.lob,ball.bounces>0)
  elseif ball.v.Z~=0 then
   local crossing=-ball.p.Z/ball.v.Z
   if crossing>=0 and crossing<t then
    local at,velocity=Rules.advanceBall(ball.p,ball.v,gravity,crossing,ball.lob,ball.bounces>0)
    t=crossing+Rules.ballLandingTime(at.Y-FLOOR,velocity.Y,gravity*1.8,ball.lob,ball.bounces>0)
   end
  end
 end
 return ball.p+Vector3.new(ball.v.X*t+0.5*(ball.curveX or 0)*t*t,-h,ball.v.Z*t),t
end
local function perfect(now,d)
 local _,t=landing()
 return Powerups.perfect(d and d.powerups,t,now-ball.bounceAt)
end
local function lobCrossesSlamZone(from,velocity,gravity,duration)
 -- Classify the whole shot at launch, independent of a receiver's current position.
 -- A blue arc advertises an overhead opportunity, not a guaranteed legal hit.
 for step=0,120 do
  local t=duration*step/120
  local position=Rules.advanceBall(from,velocity,gravity,t,true,false)
  local side=-ball.last
  local root=Vector3.new(math.clamp(position.X,-Rules.HALF_WIDTH,Rules.HALF_WIDTH),(184+HEIGHT),side*(Rules.KITCHEN+2))
  local headTop,armLength=(187+HEIGHT),4
  if Rules.overheadReach(position,root,headTop+Rules.SLAM_MIN_HEIGHT,headTop+armLength+Rules.SLAM_EXTRA_HEIGHT)
   and (position-(root+Vector3.new(0,0,-side*2))).Magnitude<=Rules.SLAM_RANGE then return true end
 end
 return false
end
local activateArmedPowers
local function launch(from,target,boost,lob,slam,momentum,soft,mishit,charge,contact)
 local now=os.clock()
 if not ball.live and activateArmedPowers then activateArmedPowers(now) end
 local arcadeGravity=arcade:gravity(now)
 local rallyScale=contact and contact.uncapped and 1 or ball.speed
 local speedScale=(slam and Rules.slamSpeedScale(rallyScale) or rallyScale)*(boost and 1.22 or 1)*(1+0.12*(momentum or 0))
 if not slam and not soft then speedScale*=1+0.22*(charge or 0) end
 -- Speed changes flight time; lobs use heavier gravity after their apex.
 if soft then speedScale*=0.65 end
 local distance=(Vector3.new(target.X,0,target.Z)-Vector3.new(from.X,0,from.Z)).Magnitude
 local gravity=GRAVITY*arcadeGravity
 local duration=slam and math.max(0.12,math.min(distance/(BASE_SPEED*1.8),math.sqrt(2*math.max(0.1,from.Y-FLOOR)/gravity)*0.75)) or math.max(0.7,distance/BASE_SPEED)
 if lob then duration=math.max(duration*1.35,1.5) end
 duration=duration/math.max(0.1,speedScale)
 if contact and contact.minDuration then duration=math.max(duration,contact.minDuration) end
 local vy=(FLOOR-from.Y+0.5*gravity*duration*duration)/duration
 local crossing=(0-from.Z)/(target.Z-from.Z)
 local crossingX=from.X+(target.X-from.X)*crossing
 local aroundPost=crossing>0 and crossing<1 and math.abs(from.X)>21 and math.abs(crossingX)>21
 if not aroundPost and not mishit and crossing>0 and crossing<1 then
  local tc=duration*crossing
  local netY=from.Y+vy*tc-0.5*gravity*tc*tc
  if netY<185.2+HEIGHT then
   duration=math.sqrt(math.max(0.01,2*((185.2+HEIGHT)-from.Y-(FLOOR-from.Y)*crossing)/(gravity*crossing*(1-crossing))))
   vy=(FLOOR-from.Y+0.5*gravity*duration*duration)/duration
  end
 end
 if lob then
  vy=Rules.lobLaunchY(from.Y-FLOOR,duration,gravity)
  if not mishit and crossing>0 and crossing<1 then
   for _=1,100 do
    local sample=Rules.advanceBall(from,Vector3.new(0,vy,0),gravity,duration*crossing,true,false)
    if sample.Y>=(185.2+HEIGHT) then break end
    duration*=1.03
    vy=Rules.lobLaunchY(from.Y-FLOOR,duration,gravity)
   end
  end
 end
 if mishit then
  -- Keep horizontal aim, but send the ball below net height without clearance assist.
  if crossing>0 and crossing<1 then
   local tc=duration*crossing
   vy=((183.3+HEIGHT)-from.Y+0.5*gravity*tc*tc)/tc
  else vy=math.min(vy,-3) end
 end
 -- Preserve the landing target while bounding the complete serve launch velocity.
 if contact and contact.maxVelocity then
  for _=1,100 do
   local velocity=Vector3.new((target.X-from.X)/duration,vy,(target.Z-from.Z)/duration)
   if velocity.Magnitude<=contact.maxVelocity then break end
   duration*=1.01
   vy=(FLOOR-from.Y+0.5*gravity*duration*duration)/duration
  end
 end
 ball.offensive=contact and contact.offensive or false
 if ball.offensive and crossing>0 and crossing<1 then
  vy+=0.4*gravity*(duration-duration*crossing)^2/duration
 end
 ball.heavy=contact and contact.heavy or false
 ball.trackingHiddenUntil=contact and contact.deceptive and os.clock()+0.5 or 0
 ball.trackingGlitchUntil=contact and contact.afterimage and os.clock()+0.65 or 0
 ball.spin=contact and contact.spin or nil
 ball.sliceBoost=contact and contact.sliceBoost or false
 ball.soft=soft; ball.slam=slam==true
 ball.atp=aroundPost and contact and contact.atp or false
 ball.deadly=contact and contact.deadly or false
 ball.hitter=contact and contact.userId or nil
 ball.lob=lob==true
 ball.p=from
 ball.g=ball.lob and vy<=0 and GRAVITY*Rules.LOB_GRAVITY_SCALE or GRAVITY
 ball.v=Vector3.new((target.X-from.X)/duration,vy,(target.Z-from.Z)/duration)
 if contact and contact.reflectedSpeed then
  local height=FLOOR-from.Y
  -- Slow calculated returns still reach the court at the specified speed.
  local reachGravity=contact.reflectedSpeed^2/math.max(0.01,math.sqrt(distance^2+height^2)+height)
  gravity=math.min(gravity,reachGravity*0.95)
  local low,high=Powerups.flightTimes(distance,height,contact.reflectedSpeed,gravity)
  if low and low>0 then
   duration=low
   local y=(FLOOR-from.Y+0.5*gravity*duration*duration)/duration
   local tc=duration*crossing
   if crossing>0 and crossing<1 and from.Y+y*tc-0.5*gravity*tc*tc<(185.2+HEIGHT) then duration=high end
   ball.v=Vector3.new((target.X-from.X)/duration,(FLOOR-from.Y+0.5*gravity*duration*duration)/duration,(target.Z-from.Z)/duration)
  end
 end
 -- Preserve the solved arc while changing travel speed, including net clearance.
 local shotMultiplier=contact and contact.speedMultiplier or 1
 local multiplier=shotMultiplier*(contact and contact.uncapped and ball.speed or 1)
 ball.v*=multiplier
 ball.flightGravity=gravity*multiplier*multiplier
 ball.g=ball.flightGravity*(ball.lob and ball.v.Y<=0 and Rules.LOB_GRAVITY_SCALE or 1)
 ball.shotMultiplier=shotMultiplier
 ball.peakSpeed=math.max(ball.peakSpeed or 1,ball.speed*shotMultiplier)
 ball.curveX=contact and contact.heatseeker and math.sign(target.X-from.X)*18 or 0
 ball.v-=Vector3.new(0.5*ball.curveX*duration/multiplier,0,0)
 ball.arcadeGravity=arcadeGravity
 ball.launchPosition=from; ball.launchVelocity=ball.v; ball.launchedAt=os.clock()
 ball.shotId=(ball.shotId or 0)+1
 ball.slamLob=ball.lob and lobCrossesSlamZone(from,ball.v,ball.flightGravity,duration/multiplier)
 ball.bounces=0; ball.bounceAt=-100; ball.live=true
 -- All viewers receive the same accepted contact, including practice-partner hits.
 contact=contact or {}
 contact.position=from; contact.direction=ball.v.Unit; contact.speed=ball.speed*shotMultiplier
 contact.slam=slam==true; contact.powered=boost==true; contact.charge=charge or 0; contact.soft=soft
 feedback:FireAllClients(contact,"ballHit")
end
local function point(winner,reason)
 if practicePaused() then return end
 if not ball.live then return end
 arcade:clearArmed()
 -- A return is only missed once the incoming ball double-bounces.
 -- Swing attempts can still be followed by a successful return or dive.
 if reason=="Double bounce" then
  for player,data in pairs(users) do
   if data.side==-winner then tell(player,"Miss!","miss") end
  end
 end
 local server=serverId and Players:GetPlayerByUserId(serverId)
 local serverData=server and users[server]
 if ball.shots==0 and winner==-servingSide and serverData
  and Powerups.retryServe(serverData.powerups,serverData.powerupMatch) then
  activatePowerup(server,"secondServe",1.5)
  serverData.stamina=100
  ball.live=false; ball.v=Vector3.zero; serveReady=false; serveDeadline=nil; nextServe=os.clock()+1
  tell(server,"SECOND SERVE / MULLIGAN + FULL STAMINA","perfect")
  return
 end
 if matchRewards then matchRewards:rally(ball.shots) end
 for player,data in pairs(users) do
  if data.side==winner then
   local root=rootOf(player)
   local wins=data.powerupMatch.speedWins or 0
   local reach=data.powerupMatch.reachStacks or 0
   Powerups.terminalWin(data.powerups,data.powerupMatch,ball.peakSpeed or ball.speed)
   Powerups.netWin(data.powerups,data.powerupMatch,root and math.abs(root.Position.X)<=20
    and root.Position.Z*data.side<=Rules.KITCHEN+4)
   if (data.powerupMatch.speedWins or 0)>wins then activatePowerup(player,"terminalVelocity",1.5) end
   if (data.powerupMatch.reachStacks or 0)>reach then activatePowerup(player,"vampiricReach",1.5) end
  end
 end
 ball.live=false; ball.v=Vector3.zero; ball.perfects=0; ball.speed=1
 local index=winner==1 and 1 or 2
 local outcome=rotation:award(winner)
 local scored=outcome=="point"
 local previousComeback=comeback.side
 Comeback.update(comeback,score,false)
 syncServing()
 banner="TEAM "..(servingSide==1 and "1" or "2")..(scored and " POINT / " or outcome=="secondServer" and " SECOND SERVER / " or " SIDE OUT / ")..reason
 serveReady=false; serveDeadline=nil
 for p,d in pairs(users) do d.powerupRally.stunUntil=0; d.powerupRally.burstUntil=0; d.diveUntil=0; d.divePoseUntil=0; d.volleyPending=false; d.serveChargeAt=nil; d.chargeAt=nil; if p.Character then p.Character:SetAttribute("ShotChargeAt",nil) end end
 nextServe=os.clock()+2.5
 local scorer=lastHitter[winner] or occupant(winner)
 local scorerName=scorer and scorer.DisplayName or "Practice Partner"
 local faultNames={
  ["Double bounce"]="Double Bounce!",["Net"]="Net Fault!",["Out"]="Out!",
  ["Short return"]="Short Return!",["Kitchen volley fault"]="Foot Fault!",
  ["Two-bounce rule: let the ball bounce"]="Two-Bounce Fault!",
  ["Wrong receiver: the diagonal player must return the serve"]="Wrong Receiver!",
  ["Serve fault: land in the diagonal service court"]="Serve Fault!",
  ["Rally over"]="Rally Over!",
 }
 matchStatus({title=scored and (scorerName.." Scored for Team "..index.."!") or outcome=="secondServer" and "Second Server!" or "Side Out!",fault=faultNames[reason] or (reason.."!")},"rallyResult")
 if scored and score[index]>=11 and math.abs(score[1]-score[2])>=2 then
  if matchRewards then matchRewards:complete(winner) end
  banner="TEAM "..index.." WINS!"
  matchStatus(banner,"point")
  nextServe=math.huge
  draftDue=false
  rematchSerial+=1
  local roster={}
  for player,data in pairs(users) do
   if data.side~=0 then
    roster[player]=true
    freezePracticePlayer(player)
   end
  end
  local startsAt=workspace:GetServerTimeNow()+0.6
  local endsAt=startsAt+INTRO_DURATION
  local cinematic={id=rematchSerial,startsAt=startsAt,endsAt=endsAt,winner=winner,
   home=teamPortraits(1),away=teamPortraits(-1),variant=courtVariant,
   environmentTitle=courtRoot:GetAttribute("EnvironmentTitle")}
  rematch={id=rematchSerial,cinematic=cinematic,endsAt=endsAt+MatchSetup.REMATCH_SECONDS,
   roster=roster,accepted={},departed={}}
  Comeback.update(comeback,score,true)
 end
 if not rematch and previousComeback~=comeback.side then
  matchStatus(comeback.side~=0 and "COMEBACK! Team "..(comeback.side==1 and "1" or "2").." gains +15% movement, reach and hit speed until tied." or "COMEBACK BOOST ENDED","point")
 end
 if rematch then return end
 if courtVariant=="Chaos" then
  rallies+=1
  if rallies%3==0 then draftDue=true end
 elseif courtVariant=="Arcade" and arcade:rally() then
  draftDue=true
 end
end
local function paddle(character)
 local hand=character:FindFirstChild("RightHand") or character:FindFirstChild("Right Arm")
 if not hand then return end
 local function attach(name,size,offset,color)
  local p=Instance.new("Part")
  p.Name=name; p.Size=size; p.Color=color; p.Material=Enum.Material.SmoothPlastic
  p.CanCollide=false; p.CanTouch=false; p.CanQuery=false; p.Massless=true
  p.CFrame=hand.CFrame*offset; p.Parent=character
  local weld=Instance.new("Weld",p); weld.Name="PaddleWeld"; weld.C0=offset; weld.Part0=hand; weld.Part1=p
  return p
 end
 attach("PaddleGrip",Vector3.new(0.3,1.2,0.3),CFrame.new(0,-0.7,0),Color3.fromRGB(35,47,52))
 local face=attach("PaddleFace",Vector3.new(1.65,2,0.3),CFrame.new(0,-2,0),Color3.fromRGB(31,193,180))
 face:SetAttribute("Paddle",true)
 require(ReplicatedStorage.Shared.CosmeticAssets).paddle(face,nil)
 Rules.updatePaddle(character)
end
local function spawnCharacter(p,c)
 local d=users[p]; if not d then return end
 local r,h
 while p.Character==c and users[p]==d and context.owner(p)==context.id do
  r=c:FindFirstChild("HumanoidRootPart"); h=c:FindFirstChildOfClass("Humanoid")
  local appearanceReady=not p.CanLoadCharacterAppearance or p:HasAppearanceLoaded()
  if r and h and (not p:GetAttribute("MatchPreparing") or (c.Parent and appearanceReady)) then break end
  task.wait(0.1)
 end
 if not r or not h or p.Character~=c or users[p]~=d or context.owner(p)~=context.id then return end
 Spectator.leave(p)
 -- Release lobby furniture before relocating an avatar to the court or spectator deck.
 local seatedAt=h.SeatPart
 h.Sit=false
 if seatedAt then
  local weld=seatedAt:FindFirstChild("SeatWeld")
  if weld and weld:IsA("Weld") and weld.Part1 and weld.Part1:IsDescendantOf(c) then weld:Destroy() end
 end
 h.WalkSpeed=WALK_SPEED; h.UseJumpPower=true; h.JumpPower=42
 local z=d.side==0 and 58 or d.side*28
 c:PivotTo(d.mode=="Lobby" and Lobby.Spawn or CFrame.lookAt(Vector3.new(d.side==0 and 40 or 0,(185+HEIGHT),z),Vector3.new(0,(185+HEIGHT),0)))
 if d.side~=0 and os.clock()<introUntil then
  local primary=p.UserId==(d.side==servingSide and serverId or receiverId)
  local position=Rules.startPosition(d.side,servingSide,serveX,primary)
  c:PivotTo(CFrame.lookAt(position,Vector3.new(position.X,(185+HEIGHT),0)))
 end
 r.AssemblyLinearVelocity=Vector3.zero; r.AssemblyAngularVelocity=Vector3.zero
 for _,name in ipairs({"PaddleFace","PaddleGrip"}) do
  local existing=c:FindFirstChild(name)
  if existing and d.side==0 then existing:Destroy() end
 end
 if d.side~=0 and not c:FindFirstChild("PaddleFace") then paddle(c) end
 d.kitchenTouched=false; d.volleyPending=false; d.diveUntil=0; d.divePoseUntil=0; d.serveChargeAt=nil; d.chargeAt=nil; if p.Character then p.Character:SetAttribute("ShotChargeAt",nil) end
 if d.side~=0 and not ball.live then serveReady=false; serveDeadline=nil end
 if d.mode=="Spectate" then Spectator.enter(p,c) end
 d.spawnedCharacter=c
 c:SetAttribute("PaddleUpSpawnSession",p:GetAttribute("MatchSessionId"))
end
local function addPlayer(p)
 if stopped or users[p] then return end
 local side=0
 joinSerial+=1
 users[p]={powerups={},powerupNames={},powerupMatch={},powerupRally=Powerups.newRally(),mode="Lobby",sessionAt=-math.huge,side=side,slot=side~=0 and availableSlot(side) or 0,joined=joinSerial,stamina=100,staminaRecoveryAt=0,lastSwing=0,diveAt=0,powerAt=0,slowAt=0,powerUntil=0,slowUntil=0,lastInput=0}
 p:SetAttribute("CourtSide",side)
 p:SetAttribute("SessionMode","Lobby")
 advanceMatchSession(p)
 p:SetAttribute("CourtId",context.id)
 p:SetAttribute("CourtHeight",HEIGHT)
 p:SetAttribute("CourtEnvironment",environments.active)
 p:SetAttribute("SlowFallEnabled",false)
 if side~=0 then rosterChanged() end
 playerConnect(p,p.CharacterRemoving,function() Spectator.leave(p) end)
 playerConnect(p,p.CharacterAppearanceLoaded,function(c)
  if users[p] and users[p].mode=="Spectate" and p.Character==c then spawnCharacter(p,c) end
 end)
 playerConnect(p,p.CharacterAdded,function(c) spawnCharacter(p,c) end)
 if p.Character then task.spawn(spawnCharacter,p,p.Character) end
end
local function leaveCourt(p)
 local d=users[p]
 if not d then return end
 local active=d.side~=0
 clearEnvironmentGravity(p)
 p:SetAttribute("EnvironmentModifier",nil)
 advanceMatchSession(p)
 d.side=0; d.slot=0
 d.variant=nil; p:SetAttribute("MatchVariant",nil)
 d.arcadeDeck=nil
 arcade:clearArmed(p)
 p:SetAttribute("PowerupDraftOpen",false)
 loadoutRemote:FireClient(p,{kind="close"})
 p:SetAttribute("SlowFallEnabled",false)
 d.diveUntil=0; d.divePoseUntil=0; d.volleyPending=false; d.serveChargeAt=nil; d.chargeAt=nil; d.chargeCooldownBlocked=nil
 d.powerUntil=0; d.slowUntil=0
 if p.Character then p.Character:SetAttribute("ShotChargeAt",nil) end
 p:SetAttribute("CourtSide",0)
 if not active or rematch then return end
 if not replacementPaused and not occupant(1) then
  local remaining,other=occupant(-1)
  if remaining then
   other.slot=availableSlot(1); other.side=1; remaining:SetAttribute("CourtSide",1)
   if remaining.Character then task.spawn(spawnCharacter,remaining,remaining.Character) end
  end
 end
 if not replacementPaused and not occupant(1) and not occupant(-1) then
  courtMode=nil; courtVariant=nil; courtModifier="None"; environmentGravityScale=1; GRAVITY=Maps.BallGravity; courtRoot:SetAttribute("EnvironmentalModifier","None"); rotation:reset(); score=rotation.score; comeback=Comeback.new()
 end
 rosterChanged()
end
local function connectSession(p,mode,variant,environment,modifier,seat,elevatorEntry)
 local d=users[p]
 if not d or type(mode)~="string" then return end
 if mode~="Lobby" and mode~="Spectate" and mode~="Practice" and mode~="1V1" and mode~="2V2" and mode~="1V2" then return end
 if mode~="Lobby" and mode~="Spectate" and not MatchSetup.modes[variant] then
  session:FireClient(p,false,"Choose Classic or Arcade first."); return
 end
 environment=environment or (courtMode and environments.active or "Rooftop")
 if mode~="Lobby" and mode~="Spectate" and not CourtEnvironments.valid(environment) then
  session:FireClient(p,false,"Choose Rooftop or Moon first."); return
 end
 if mode~="Lobby" and mode~="Spectate" and not MatchSetup.valid(variant,environment,modifier) then
  session:FireClient(p,false,"Invalid map or environmental modifier."); return
 end
 local now=os.clock()
 if not seat and now-d.sessionAt<0.5 then session:FireClient(p,false,"Please wait a moment before switching."); return end
 d.sessionAt=now
 if mode==d.mode and (d.side==0 or (variant==d.variant and environment==environments.active and modifier==courtModifier)) then session:FireClient(p,true,"Already connected."); return end
 if mode=="Lobby" or mode=="Spectate" then
  leaveCourt(p); d.mode=mode
  p:SetAttribute("CourtEnvironment",environments.active)
 else
  -- Validate before leaving, so a rejected choice never disrupts a live match.
  if courtMode and (courtMode~=mode or courtVariant~=variant or environments.active~=environment or courtModifier~=modifier) then
   session:FireClient(p,false,"Court is in "..environments.active.." / "..courtMode.." / "..courtVariant..". Join those settings, spectate, or wait for it to empty.")
   return
  end
  local homeLimit=mode=="2V2" and 2 or 1
  local awayLimit=(mode=="2V2" or mode=="1V2") and 2 or 1
  local home,away=#teamPlayers(1),#teamPlayers(-1)
  if (mode=="Practice" and home+away>0) or (home>=homeLimit and away>=awayLimit) then
   session:FireClient(p,false,"Court is full. Choose Spectate to watch.")
   return
  end
  advanceMatchSession(p)
  if mode=="Practice" then practice:reset() end
  local environmentChanged=environments.active~=environment
  environments:set(environment)
  if environmentChanged then
   for spectator,data in pairs(users) do
    if data.mode=="Spectate" and spectator.Character then Spectator.enter(spectator,spectator.Character) end
   end
  end
  courtMode=mode
  courtModifier=modifier
  environmentGravityScale=Maps.gravityScale(environment,modifier)
  GRAVITY=Maps.BallGravity*environmentGravityScale
  courtRoot:SetAttribute("EnvironmentalModifier",modifier)
  for viewer in pairs(users) do viewer:SetAttribute("CourtEnvironment",environment) end
  p:SetAttribute("EnvironmentModifier",modifier)
  courtVariant=variant; d.variant=variant; p:SetAttribute("MatchVariant",variant)
  d.side=(home<homeLimit and (home<=away or away>=awayLimit)) and 1 or -1
  if seat then
   Spectator.leave(p)
   d.side=seat.side
  end
  d.slot=seat and seat.slot or availableSlot(d.side); d.mode=mode
  p:SetAttribute("CourtSlot",d.slot)
  p:SetAttribute("CourtSide",d.side)
  d.stamina=100; d.powerUntil=0; d.slowUntil=0
  rosterChanged(elevatorEntry)
 end
 p:SetAttribute("SessionMode",d.mode)
 if p.Character then task.spawn(spawnCharacter,p,p.Character) end
 session:FireClient(p,true,"Connected.")
end
local function prepareServe()
 if loadoutPending then return end
 syncServing()
 if not occupant(1) or (courtMode~="Practice" and not occupant(-1)) then return end
 table.clear(lastHitter)
 botStunUntil=0
 for _,d in pairs(users) do d.powerupRally=Powerups.newRally(); d.diveHeld=false end
 for p,d in pairs(users) do
  local r,h=rootOf(p)
  if d.side~=0 and r and h and h.Health>0 then
   local primary=p.UserId==(d.side==servingSide and serverId or receiverId)
   local position=Rules.startPosition(d.side,servingSide,serveX,primary)
   p.Character:PivotTo(CFrame.lookAt(position,Vector3.new(position.X,(185+HEIGHT),0)))
   r.AssemblyLinearVelocity=Vector3.zero
   d.diveUntil=0; d.divePoseUntil=0; d.volleyPending=false; d.kitchenTouched=false; d.serveChargeAt=nil; d.chargeAt=nil; if p.Character then p.Character:SetAttribute("ShotChargeAt",nil) end
  end
 end
 if servingSide==-1 and not occupant(-1) then botX=serveX; botZ=-46
 else botX=-serveX; botZ=-46 end
 botShotId=nil; botAttempted=false; botSwingAt=0
 botTarget=Vector3.new(botX,0,botZ)
 ball.outLanding=nil; ball.peakSpeed=1
 ball.p=Vector3.new(serveX,(184+HEIGHT),servingSide*46)
 ball.v=Vector3.zero; ball.speed=1; ball.perfects=0; ball.shots=0
 ball.bounces=0; ball.bounceAt=-100; ball.last=servingSide
 serveReady=true
 practiceServeSerial+=1
 serveDeadline=workspace:GetServerTimeNow()+Rules.SERVE_TIMEOUT
 if courtMode=="Practice" and servingSide==-1 and serverId==0 then serveDeadline=nil end
 banner="TEAM "..(servingSide==1 and "1" or "2").." / SERVER "..rotation.number.." TO SERVE"
end
local function facingTarget(from,r,side,depth)
 local direction,momentum=Rules.shotAim(r.CFrame,r.AssemblyLinearVelocity,from)
 depth+=momentum*4
 -- Facing plus a bounded movement offset; out shots remain possible.
 local distance=math.abs(-side*depth-from.Z)/math.max(0.25,math.abs(direction.Z))
 return from+direction*math.clamp(distance,12,110),momentum
end
local function serve(p,d,r,h)
 if not serveReady or practicePaused() or (courtMode=="Practice" and servingSide==-1 and serverId==0) then return end
 if os.clock()<d.lastSwing then return end
 if not serveDeadline or workspace:GetServerTimeNow()>=serveDeadline then return end
 if not d.serveChargeAt then return end
 local _,offset,accuracy,grade=Rules.serveTiming(d.serveChargeAt,workspace:GetServerTimeNow())
 if not Rules.canServe(p.UserId,serverId,serveReady) then
  tell(p,"WAIT FOR THE DESIGNATED SERVER","info"); return
 end
 if not Rules.servePositionValid(r.Position,d.side,serveX,h.FloorMaterial~=Enum.Material.Air) then
  tell(p,"Foot Fault! Serve from behind the baseline on the marked side.","fault"); return
 end
 local from=Rules.heldBallPosition(p.Character) or Vector3.new(r.Position.X,(184+HEIGHT),r.Position.Z)
 -- Keep the held visual in the hand; raise only the launch for small avatars.
 from=Vector3.new(from.X,math.max(from.Y,Rules.SERVE_BALL_Y+HEIGHT),from.Z)
 lastHitter[servingSide]=p
 if Powerups.has(d.powerups,"serveVolley") then d.powerupRally.burstUntil=os.clock()+3; activatePowerup(p,"serveVolley",3) end
 d.serveChargeAt=nil; d.chargeAt=nil; if p.Character then p.Character:SetAttribute("ShotChargeAt",nil) end
 serveReady=false; serveDeadline=nil; ball.last=servingSide; ball.shots=0
 local target=Rules.timedServeTarget(servingSide,serveX,offset)
 ball.speed=Rules.servePower(offset+1)
 d.lastSwing=os.clock()+Rules.HIT_COOLDOWN
 p.Character:SetAttribute("HitReadyAt",workspace:GetServerTimeNow()+Rules.HIT_COOLDOWN)
 launch(from,Vector3.new(target.X,FLOOR,target.Z),false,false,false,0,nil,offset<Rules.SERVE_NET_OFFSET,0,{userId=p.UserId,maxVelocity=offset>=Rules.SERVE_NET_OFFSET and Rules.MAX_SERVE_VELOCITY or nil})
 feedback:FireClient(p,{grade=grade,offset=offset,accuracy=accuracy},"serveTiming")
 feedback:FireAllClients({userId=p.UserId,backhand=false,contact=from,direction=ball.v.Unit,charge=accuracy},"swing")
 banner="SERVE  /  LET IT BOUNCE"
end
-- No delayed tasks: one countdown is advanced by the authoritative heartbeat.
local function autoBotServe()
 local config=PracticeSession.Profiles[practice.difficulty]
 botSwingAt=os.clock()+0.28
 serveReady=false; serveDeadline=nil; ball.last=servingSide; ball.shots=0
 ball.speed=Rules.servePower(1)
 local from=Rules.heldBallPosition(bot) or Vector3.new(serveX,(184+HEIGHT),servingSide*46)
 launch(from,Rules.serveTarget(nil,servingSide,serveX),false,false,false,0,nil,false,0,
  {maxVelocity=Rules.MAX_SERVE_VELOCITY,speedMultiplier=math.min(1,config.speed)})
 banner="BOT SERVE / LET IT BOUNCE"
end
connect(practiceRemote.OnServerEvent,function(p,action,value,revision)
 if rematch then return end
 local d=users[p]
 if courtMode~="Practice" or not d or d.mode~="Practice" or d.side~=1 or occupant(1)~=p then return end
 if revision~=practice.revision then return end
 if action=="Difficulty" then
  local wasPaused=practice.paused
  if type(value)~="string" or not practice:select(value) then return end
  releasePracticePlayers()
  rotation:reset(); score=rotation.score
  rosterChanged()
  introUntil=0; matchIntro=nil; nextServe=os.clock()
  botSlowUntil=0; botStunUntil=0; botReactAt=0; botThinkAt=0
  d.stamina=100; d.powerAt=0; d.slowAt=0; d.powerUntil=0; d.slowUntil=0
  d.lastSwing=0; d.diveAt=0; d.chargeShotAt=0
  if p.Character then p.Character:SetAttribute("HitReadyAt",0) end
  prepareServe()
  if draftDue then serveReady=false; serveDeadline=nil end
  banner="PRACTICE / "..string.upper(practice.difficulty)
  if wasPaused then practice:setPaused(true); freezePracticePlayer(p) end
 elseif action=="Paused" and practice:setPaused(value) then
  if practice.paused then
   for player,data in pairs(users) do
    if data.mode=="Practice" then
     data.serveChargeAt=nil; data.chargeAt=nil; data.diveUntil=0; data.divePoseUntil=0; data.diveHeld=false
     if player.Character then player.Character:SetAttribute("ShotChargeAt",nil) end
     freezePracticePlayer(player)
    end
   end
  else
   releasePracticePlayers()
   if ball.live then
    -- Restart the interrupted rally safely, retaining score, server and difficulty.
    ball.live=false; ball.v=Vector3.zero; serveReady=false; serveDeadline=nil
    practice:step(nil,0); practice.flash=0
    prepareServe()
   end
  end
 end
end)
-- Keep all practice deadlines at their remaining duration while paused.
local function suspendPracticeTimers(dt)
 arcade:pause(dt)
 nextServe+=dt
 if introUntil>0 then introUntil+=dt end
 if matchIntro then matchIntro.endsAt+=dt end
 if introLoadDeadline>0 then introLoadDeadline+=dt end
 if draft then draft.endsAt+=dt end
 if serveDeadline then serveDeadline+=dt end
 for _,key in ipairs({"bounceAt","launchedAt","trackingHiddenUntil","trackingGlitchUntil"}) do
  if ball[key] then ball[key]+=dt end
 end
 botSlowUntil+=dt; botStunUntil+=dt; botReactAt+=dt; botThinkAt+=dt; botSwingAt+=dt
 for _,d in pairs(users) do
  if d.mode=="Practice" or replacementPaused then
   for _,key in ipairs({"lastSwing","diveAt","powerAt","slowAt","powerUntil","slowUntil","staminaRecoveryAt","chargeShotAt"}) do
    if d[key] then d[key]+=dt end
   end
   for _,key in ipairs({"diveStarted","burstUntil","stunUntil"}) do
    if d.powerupRally[key] then d.powerupRally[key]+=dt end
   end
   for key,value in pairs(d.powerupPulses or {}) do d.powerupPulses[key]=value+dt end
  end
 end
 for _,slot in pairs(powerups.slots) do
  slot.nextSpawn+=dt
  if slot.pickup then slot.pickup.born+=dt end
 end
 for _,burst in ipairs(powerups.bursts) do burst.at+=dt; burst.pickup.born+=dt end
end
-- FloorMaterial can lag on a client-owned character. Verify actual support at
-- foot height before deciding whether an incoming lob is an airborne slam.
local function groundedForShot(character,root)
 local h=character.Humanoid
 if h.FloorMaterial==Enum.Material.Air then return false end
 if not root.Size then return true end -- Isolated server-rule fixtures.
 local standing=root.Size.Y*0.5+h.HipHeight
 if h.RigType==Enum.HumanoidRigType.R6 then
  local leg=character:FindFirstChild("Left Leg")
  standing+=leg and leg.Size.Y or 2
 end
 local params=RaycastParams.new()
 params.FilterType=Enum.RaycastFilterType.Exclude
 params.FilterDescendantsInstances={character}
 params.RespectCanCollide=true
 return workspace:Raycast(root.Position,Vector3.new(0,-standing-0.1,0),params)~=nil
end
local function overheadStatus(p,r)
  local face=p.Character:FindFirstChild("PaddleFace")
  local center=face and face.Position or r.Position
  local distance=(ball.p-center).Magnitude
  local minY,maxY=Rules.slamBounds(p.Character,r)
  local overhead=Rules.contactInFront(ball.p,r.CFrame) and distance<=Rules.SLAM_RANGE and Rules.overheadReach(ball.p,r.Position,minY,maxY)
 return distance,overhead
end
local function slamQuality(p,d,r,now,overhead)
 local grounded=groundedForShot(p.Character,r)
 local diving=now<(d.divePoseUntil or d.diveUntil or 0)
 if Rules.airborneLobSlam(ball.lob,grounded,diving) then
  local distance,inOverhead=overheadStatus(p,r)
  if Rules.contactInFront(ball.p,r.CFrame) and (distance<=Rules.HIT_RANGE or inOverhead) then return "perfect" end
 end
 local jumping=Rules.jumpSlam(r.Position,d.side,grounded,diving)
 if not overhead and not jumping then return nil end
 local minY=Rules.slamBounds(p.Character,r)
 local contact=r.Position+r.CFrame.LookVector*5
 contact=Vector3.new(contact.X,jumping and r.Position.Y+1.5 or minY+1,contact.Z)
 return Rules.slamTiming(ball.p,ball.v,contact,Powerups.has(d.powerups,"perfectVision"))
end
local function slamReady(p,d,now)
 local r,h=rootOf(p)
 if not r or not h or h.Health<=0 or d.side==0 then return false end
 if not ball.live or ball.last==d.side or ball.p.Z*d.side< -1 then return false end
 if ball.shots==0 and receiverId and p.UserId~=receiverId then return false end
 if Rules.returnFault(ball.bounces,ball.shots,Rules.kitchenHitFault(r.Position,groundedForShot(p.Character,r),d.kitchenTouched)) then return false end
 local _,overhead=overheadStatus(p,r)
 return slamQuality(p,d,r,now,overhead)=="perfect"
end
local function tryReturn(p,d,r,now,automatic,softRequested,charge,shotKind)
  if arcade:effect(p,"slide",now) then return false end
  charge=charge or 0
  local distance,overhead=overheadStatus(p,r)
  local backhand=r.CFrame:PointToObjectSpace(ball.p).X<0
  local bonus,extension=Powerups.extraReach(d.powerups,d.powerupMatch,backhand)
  local reach=(1+((d.powerups and d.powerups.reach) or 0)+bonus)*(Comeback.active(comeback,d.side) and Comeback.HIT or 1)*arcade:reach(p,now)
  local fire=Powerups.onFire(d.powerups,d.powerupRally,ball.shots+1)
  local guided=Powerups.has(d.powerups,"thirdShot") and ball.shots==1 and d.side==servingSide
  local feint=shotKind=="Lob" and d.chargeAt~=nil and overhead and Powerups.has(d.powerups,"baitSwitch")
  local shield=shotKind=="Deflect"
  local incomingSpeed=ball.v.Magnitude
  local diving=now<(d.divePoseUntil or d.diveUntil or 0)
  local deceptive=not shield and d.diveHeld and Powerups.has(d.powerups,"deceptiveDrop")
  local offensive=not shield and diving and Powerups.has(d.powerups,"offensiveDive")
  local heavy=Powerups.apex(d.powerups,ball.bounces,ball.v.Y,ball.g or GRAVITY)
  local grounded=groundedForShot(p.Character,r)
  if Powerups.warden(d.powerups,r.Position.Z*d.side,r.Position.X,Vector3.new(r.AssemblyLinearVelocity.X,0,r.AssemblyLinearVelocity.Z).Magnitude,grounded) then
   local face=p.Character:FindFirstChild("PaddleFace")
   local center=(face and face.Position or r.Position)+r.CFrame.LookVector*Rules.HIT_RANGE*reach*0.25
   -- Union with the normal sphere: only the forward intercept volume is added.
   distance=math.min(distance,(ball.p-center).Magnitude)
  end
  local airborneLob=Rules.airborneLobSlam(ball.lob,grounded,diving)
  if airborneLob then
   -- The aerial lob return takes precedence over soft/lob/slice and guided variants.
   softRequested=false; shotKind=nil; shield=false; guided=false; feint=false; deceptive=false
  end
  local slamTiming=not softRequested and shotKind~="Lob" and shotKind~="Slice" and not shield
   and not guided and not feint and not deceptive and slamQuality(p,d,r,now,overhead) or nil
  local inReach=Rules.contactInFront(ball.p,r.CFrame) and (distance<=Rules.HIT_RANGE*reach+extension or overhead or (not airborneLob and slamTiming~=nil))
  local valid=ball.live and ball.last~=d.side and ball.p.Z*d.side>=-1 and inReach
  local jumpSlamContact=not grounded and not diving and valid and ball.live and ball.lob
  if jumpSlamContact then slamTiming="perfect" end
  if automatic and not valid then return false end
  local clean=valid and (distance<=Rules.PERFECT_RANGE*reach*(Powerups.has(d.powerups,"carbonFiber") and 1.15 or 1)+extension or overhead) and perfect(now,d)
  if guided or feint or deceptive or shield then clean=valid end
  if ball.spin and not fire and not guided and not feint and not deceptive and not shield then
   clean=clean and (perfect(now,d) and distance<=Rules.PERFECT_RANGE*reach*(Powerups.has(d.powerups,"carbonFiber") and 1.15 or 1)+extension or overhead)
  end
  if slamTiming then clean=valid and slamTiming=="perfect" end
  if not Rules.hitReady(now,d.lastSwing,clean) then return false end
  local cooldown=Rules.HIT_COOLDOWN*arcade:swingScale(p,now)
  d.lastSwing=clean and now or now+cooldown
  p.Character:SetAttribute("HitReadyAt",workspace:GetServerTimeNow()+(clean and 0 or cooldown))
  if not valid then
   feedback:FireAllClients({userId=p.UserId,backhand=backhand,soft=softRequested and Rules.softShot(r.Position,d.side) or nil},"swing")
   -- An out-of-range swing does not end the return opportunity; report faults only when the rally resolves.
   return
  end
  if ball.shots==0 and receiverId and p.UserId~=receiverId then
   point(-d.side,"Wrong receiver: the diagonal player must return the serve"); return false
  end
  local kitchenFault=Rules.kitchenHitFault(r.Position,grounded,d.kitchenTouched)
  local fault=Rules.returnFault(ball.bounces,ball.shots,kitchenFault)
  if fault then point(-d.side,fault); return false end
  if ball.deadly then point(ball.last,"Unreturnable paddle strike"); return true end
  if ball.bounces==0 and ball.soft=="dink" and ball.hitter then
   local prior=Players:GetPlayerByUserId(ball.hitter)
   if prior and users[prior] then Powerups.dink(users[prior].powerupRally,false) end
  end
  local humanoid=p.Character:FindFirstChildOfClass("Humanoid")
  local erne=Powerups.has(d.powerups,"erne") and ball.bounces==0 and ball.shots>=2
   and math.abs(r.Position.X)>Rules.HALF_WIDTH+1 and math.abs(r.Position.Z)<=Rules.KITCHEN+4
   and humanoid and humanoid.FloorMaterial==Enum.Material.Air and not d.kitchenTouched
  if erne and not slamTiming then clean=true end
  if ball.bounces==0 then d.volleyPending=true; d.volleySettled=0 end
  local _,timeToBounce=landing()
  local quality=Rules.shotQuality(clean,timeToBounce,now-ball.bounceAt)
  local soft=(guided or feint or deceptive) and "drop" or softRequested and clean and Rules.softShot(r.Position,d.side) or nil
  if soft or (shotKind=="Slice" and clean) then quality="perfect" end
  if shotKind=="Lob" and not feint and not guided and not deceptive then quality="lob"; soft=nil end
  if matchRewards then matchRewards:contact(p) end
  local serveReturn=ball.shots==0
  ball.shots+=1
  local slam=slamTiming~=nil
  local jumpSlam=slam and not grounded and not diving
  if slam then quality=slamTiming end
  local restored=clean and ball.speed<1
  if clean then ball.perfects+=1 end
  local charged=charge>0 and not soft and not softRequested and not slam
  if charged then
   d.chargeShotAt=now+1
   p.Character:SetAttribute("ChargedShotReadyAt",workspace:GetServerTimeNow()+1)
  end
  local accelerationMessage
  ball.speed,accelerationMessage=Powerups.acceleration(d.powerups,d.powerupRally,ball.speed,clean,slam,charged,Rules.returnSpeed)
  local calculated=serveReturn and not diving and not soft and shotKind~="Lob" and shotKind~="Slice" and Powerups.has(d.powerups,"calculatedReturn")
  if calculated then ball.speed*=0.8 end
  local target,momentum=facingTarget(ball.p,r,d.side,soft and (soft=="dink" and 7 or 10) or (slam and 35 or 27))
  if charged and not clean then
   local timingError=math.min(timeToBounce,now-ball.bounceAt)
   local severity=math.clamp((timingError-0.23)/0.42,0.25,1)
   target=Rules.chargeTarget(ball.p,target,charge,severity,math.random()*2-1,math.random())
  end
  if guided or feint or deceptive or shield then
   local opponent=occupant(-d.side)
   local opponentRoot=opponent and rootOf(opponent)
   local aimX=opponentRoot and opponentRoot.Position.X or botX
   -- Guidance reduces lateral aim error by 40%; feints and shields use a safe center target.
   local x=guided and aimX+(target.X-aimX)*0.6 or target.X
   target=Vector3.new(math.clamp(x,-17,17),FLOOR,-d.side*(shield and 27 or 7))
  end
  local multiplier=1
  if not soft and not slam and not shield and quality~="lob" and shotKind~="Lob" and shotKind~="Slice" and Powerups.has(d.powerups,"dinkSpecialist") then
   multiplier=Powerups.drive(d.powerupRally,r.Position.Z*d.side>=Rules.BASELINE-4)
  end
  local dinkBoost=multiplier>1
  if Comeback.active(comeback,d.side) then multiplier*=Comeback.HIT end
  if soft~="dink" then Powerups.dink(d.powerupRally,false) end
  local deadly=(erne and clean) or (fire and slam and clean and not d.powerupRally.overchargeUsed)
  if erne then multiplier*=3 end
  if fire and slam and clean then d.powerupRally.overchargeUsed=true end
  if feint then
   for _,opponent in ipairs(teamPlayers(-d.side)) do
    local enemy=users[opponent]; local enemyRoot=rootOf(opponent)
    if enemyRoot and enemyRoot.AssemblyLinearVelocity.Z*enemy.side>1 then enemy.powerupRally.stunUntil=now+1 end
   end
   if courtMode=="Practice" and botTarget.Z<botZ then botStunUntil=now+1 end
   tell(p,"BAIT AND SWITCH!","perfect")
  end
  local rhythm=clean and ball.shots+1>10 and Powerups.has(d.powerups,"rhythmMaster")
  local afterimage=Powerups.has(d.powerups,"afterimage") and now-d.powerupRally.diveStarted<=1
  if offensive then
   for _,opponent in ipairs(teamPlayers(-d.side)) do
    local data=users[opponent]
    if Powerups.onFire(data.powerups,data.powerupRally,ball.shots+1) then offensive=false; break end
   end
   if offensive and not slam then quality="perfect" end
  end
  if slam then target=Rules.slamTarget(target,d.side,quality) end
  local triggered={thirdShot=guided,baitSwitch=feint,deflector=shield,erne=erne and clean,overcharge=fire and slam and clean,
   deceptiveDrop=deceptive,offensiveDive=offensive,apexPredator=heavy,rhythmMaster=rhythm,afterimage=afterimage,
   calculatedReturn=calculated,sliceDice=shotKind=="Slice",dinkSpecialist=dinkBoost,
   perfectVision=clean,carbonFiber=clean,phantom=backhand,
   momentumShift=accelerationMessage=="MOMENTUM SHIFT! +15%",terminalVelocity=accelerationMessage=="TERMINAL VELOCITY! +8%"}
  for id,active in pairs(triggered) do if active then activatePowerup(p,id) end end
  local powered=clean and not soft and now<d.powerUntil
  d.powerUntil=0
  ball.last=d.side; lastHitter[d.side]=p
  local positions={}
  for _,opponent in ipairs(teamPlayers(-d.side)) do local root=rootOf(opponent); if root then table.insert(positions,root.Position) end end
  if courtMode=="Practice" then table.insert(positions,Vector3.new(botX,(184+HEIGHT),botZ)) end
  local heatTarget=not airborneLob and arcade:heatTarget(p,now,positions,d.side) or nil
  if heatTarget then target=heatTarget; quality="perfect"; soft=nil; slam=false end
  launch(ball.p,Vector3.new(target.X,FLOOR,target.Z),powered,quality=="lob",slam,momentum,soft,quality=="net",charged and charge or 0,{userId=p.UserId,clean=clean,jumpSlam=jumpSlam and slam,heatseeker=heatTarget~=nil,
   reflectedSpeed=shield and incomingSpeed*2 or calculated and incomingSpeed*0.8 or nil,
   offensive=offensive,heavy=heavy,deceptive=deceptive,afterimage=afterimage,
   uncapped=Powerups.has(d.powerups,"terminalVelocity") and not shield and not calculated,speedMultiplier=multiplier,spin=(guided or offensive) and "topspin" or shotKind=="Slice" and "slice" or nil,
   sliceBoost=Powerups.has(d.powerups,"sliceDice"),atp=Powerups.has(d.powerups,"atpAssassin"),deadly=deadly})

  feedback:FireAllClients({userId=p.UserId,backhand=backhand,slam=slam or deceptive,hidePaddle=rhythm,contact=ball.p,direction=ball.v.Unit,charge=charge,soft=not deceptive and (soft or (softRequested and Rules.softShot(r.Position,d.side) or nil)) or nil},"swing")
  local message=restored and (slam and "SLAM!  SPEED RESET TO 1.00x" or "PERFECT!  SPEED RESET TO 1.00x")
   or (slam and (jumpSlam and "JUMP SLAM!  +10%" or "SLAM!  +10%") or (clean and "PERFECT!  +5%" or "LOB RETURN  /  -5%"))
  if charged and clean then message="CHARGED RETURN!  +7%"
  elseif charged and quality~="net" then message="MISTIMED CHARGE  /  WIDE RETURN" end
  if soft then message=soft=="dink" and "PERFECT DINK!" or "PERFECT DROP!"
  elseif quality=="net" then message="BAD TIMING  /  LOW CONTACT" end
  if accelerationMessage and not slam then message=accelerationMessage end
  if jumpSlam then message=restored and "JUMP SLAM!  SPEED RESET TO 1.00x" or "JUMP SLAM!  +10%" end
  if slam and quality=="net" then message="EARLY SLAM / NET"
  elseif slam and quality=="out" then message="LATE SLAM / OUT" end
  feedback:FireAllClients({userId=p.UserId,text=message,tone=clean and "good" or (quality=="net" or quality=="out" or charged) and "bad" or "neutral"},"playerText")
  d.diveUntil=0
  return true
end
connect(arcadeRemote.OnServerEvent,function(p,index)
 if rematch then return end
 local d=users[p]; local now=os.clock()
 if not d or d.side==0 or d.variant~="Arcade" or courtVariant~="Arcade" or practicePaused()
  or now<introUntil or loadoutPending or draft or draftDue or p:GetAttribute("LeaveConfirmationOpen") then return end
 local root,humanoid=rootOf(p)
 if not root or not humanoid or humanoid.Health<=0 then return end
 if not ball.live then
  if serveReady then arcade:arm(p,index,now) end
  return
 end
 local opponents=teamPlayers(-d.side)
 if courtMode=="Practice" then table.insert(opponents,"PracticeBot") end
 local card=arcade:activate(p,index,now,d.side,opponents,root,world,courtVariant=="Chaos")
 if card then tell(p,card.name:upper(),"perfect") end
end)
activateArmedPowers=function(now)
 for p,d in pairs(users) do
  if d.side==0 then continue end
  local root,humanoid=rootOf(p)
  if not root or not humanoid or humanoid.Health<=0 then arcade:clearArmed(p); continue end
  local opponents=teamPlayers(-d.side)
  if courtMode=="Practice" then table.insert(opponents,"PracticeBot") end
  for _,card in ipairs(arcade:activateArmed(p,now,d.side,opponents,root,world,courtVariant=="Chaos")) do
   tell(p,card.name:upper(),"perfect")
  end
 end
end
connect(input.OnServerEvent,function(p,action,moveIntent)
 if rematch then return end
 local d=users[p]
 if not d or d.side==0 or type(action)~="string" or practicePaused() then return end
 local now=os.clock()
 if action=="DiveHeld" then d.diveHeld=moveIntent==true; return end
 if now<d.powerupRally.stunUntil and action=="Dive" then return end
 if now<introUntil or loadoutPending or draft or draftDue then return end
 -- Release/cancel must survive the flood gate, even for a very quick tap.
 if action=="ChargeCancel" then d.serveChargeAt=nil; d.chargeAt=nil; if p.Character then p.Character:SetAttribute("ShotChargeAt",nil) end; return end
 local releasedCharge
 if action=="ChargeRelease" then
  if not d.chargeAt then return end
  releasedCharge=Rules.chargeAmount(d.chargeAt,now); d.serveChargeAt=nil; d.chargeAt=nil; if p.Character then p.Character:SetAttribute("ShotChargeAt",nil) end
  if ball.live and releasedCharge>0 and now<(d.chargeShotAt or 0) then releasedCharge=0; d.chargeCooldownBlocked=true end
 end
 -- Remote flood protection does not impose a gameplay cooldown on perfect returns.
 if releasedCharge==nil and action~="ServeTimingStop" and action~="ServeChargeStart" and now-d.lastInput<0.015 then return end
 d.lastInput=now
 local r,h=rootOf(p)
 if not r or not h or h.Health<=0 then return end
 if action=="ServeChargeStart" then
  if not serveReady or not serveDeadline or workspace:GetServerTimeNow()>=serveDeadline then return end
  if not Rules.canServe(p.UserId,serverId,serveReady) then return end
  d.serveChargeAt=d.serveChargeAt or workspace:GetServerTimeNow()
  p.Character:SetAttribute("ShotChargeAt",d.serveChargeAt)
 elseif action=="ChargeStart" then
  if not ball.live and not Rules.canServe(p.UserId,serverId,serveReady) then return end
  d.chargeAt=d.chargeAt or now
  p.Character:SetAttribute("ShotChargeAt",workspace:GetServerTimeNow())
 elseif action=="ChargeRelease" then
  if ball.live then
   local hit=tryReturn(p,d,r,now,false,false,releasedCharge)
   if hit and d.chargeCooldownBlocked then tell(p,"CHARGED SHOT RECHARGING  /  NORMAL HIT","info") end
   d.chargeCooldownBlocked=nil
  else serve(p,d,r,h) end
 elseif action=="ServeTimingStop" or action=="Serve" or (action=="Swing" and not ball.live) then
  serve(p,d,r,h)
 elseif action=="Dive" then
  if not Rules.canDive(d.stamina/(d.powerupRally.lava and 2 or 1),d.diveAt,now) then return end
  d.serveChargeAt=nil; d.chargeAt=nil; if p.Character then p.Character:SetAttribute("ShotChargeAt",nil) end
  local cooldown=Rules.DIVE_COOLDOWN*(1-((d.powerups and d.powerups.dive) or 0))
  d.stamina=math.max(0,d.stamina-Rules.DIVE_STAMINA_COST*(d.powerupRally.lava and 2 or 1)); d.diveAt=now+cooldown
  d.staminaRecoveryAt=now+Rules.STAMINA_RECOVERY_DELAY
  local moveTime,poseTime=Powerups.diveDuration(d.powerups)
  d.diveUntil=now+moveTime; d.divePoseUntil=now+poseTime; d.diveCharacter=p.Character
  d.powerupRally.diveStarted=now
  activatePowerup(p,"quickRecovery",poseTime); activatePowerup(p,"afterimage",2)
  local delta=ball.live and ball.p-r.Position or Vector3.zero
  if typeof(moveIntent)~="Vector3" or moveIntent.X~=moveIntent.X or moveIntent.Z~=moveIntent.Z then
   moveIntent=h.MoveDirection
  end
  moveIntent=Vector3.new(math.clamp(moveIntent.X,-1,1),0,math.clamp(moveIntent.Z,-1,1))
  local direction=Rules.diveDirection(moveIntent,r.CFrame.LookVector,delta)
  feedback:FireAllClients({userId=p.UserId,direction=direction.Unit,moveTime=moveTime,poseTime=poseTime,afterimage=Powerups.has(d.powerups,"afterimage"),diveReadyAt=workspace:GetServerTimeNow()+cooldown},"diveMotion")
  tell(p,"DIVE","dive")
 elseif action=="Power" then
  if not MatchSetup.abilities(courtVariant) then return end
  if now<d.powerAt then return end
  d.powerAt=now+10; d.powerUntil=now+5
  tell(p,"POWER SHOT ARMED  /  5s","power")
 elseif action=="Slow" then
  if not MatchSetup.abilities(courtVariant) then return end
  if now<d.slowAt then return end
  d.slowAt=now+12
  local opponents=teamPlayers(-d.side)
  if #opponents==0 then botSlowUntil=now+2.5 end
  for _,opponent in ipairs(opponents) do
   users[opponent].slowUntil=now+2.5; tell(opponent,"SLOWED  /  2.5s","slow")
  end
  tell(p,"OPPONENT SLOWED","power")
 elseif action=="Lob" or action=="Slice" then
  if ball.live then tryReturn(p,d,r,now,false,false,0,action) end
  d.serveChargeAt=nil; d.chargeAt=nil; if p.Character then p.Character:SetAttribute("ShotChargeAt",nil) end
 elseif action=="Swing" or action=="SoftShot" then
  d.serveChargeAt=nil; d.chargeAt=nil; if p.Character then p.Character:SetAttribute("ShotChargeAt",nil) end
  if ball.live then tryReturn(p,d,r,now,false,action=="SoftShot") end
 end
end)
local function declineRematch(departing)
 local vote=rematch
 rematch=nil
 context.onRematchDeclined(vote.roster,departing)
end
local accumulator,broadcast=0,0
connect(RunService.Heartbeat,function(dt)
 if stopped or not next(users) then return end
 if rematch then
  local time=workspace:GetServerTimeNow()
  if rematch.cinematic and time>=rematch.cinematic.endsAt then
   rematch.cinematic=nil
   releasePracticePlayers()
   if next(rematch.departed) then declineRematch(); return end
  end
  if time>=rematch.endsAt then declineRematch(); return end
 end
 local now=os.clock()
 if not replacementPaused and matchIntro and matchIntro.loading then
  local ready=true
  local roster={}
  for player,data in pairs(users) do
   if data.side~=0 then
    roster[player]=true
    ready=ready and readyForIntro(player)
   end
  end
  if ready then
   local startDelay=0.35
   matchIntro.loading=false
   matchIntro.startsAt=workspace:GetServerTimeNow()+startDelay
   matchIntro.endsAt=matchIntro.startsAt+INTRO_DURATION
   introUntil=now+startDelay+INTRO_DURATION; nextServe=introUntil; introLoadDeadline=0
  elseif now>=introLoadDeadline then
   matchIntro=nil; introUntil=0
   if context.onIntroTimeout then context.onIntroTimeout(roster) end
  end
 end
 if matchIntro and now>=introUntil then
  for player,data in pairs(users) do
   if data.side~=0 then player:SetAttribute("MatchPreparing",nil) end
  end
  matchIntro=nil
 end
 local paused=practicePaused()
 if paused then suspendPracticeTimers(dt) else updateDraft(now); arcade:update(now) end
 if not paused and courtVariant=="Chaos" then
  local participants={}
  for p,d in pairs(users) do if d.side~=0 then table.insert(participants,{player=p,side=d.side}) end end
  if courtMode=="Practice" and not occupant(-1) then
   table.insert(participants,{player="PracticeBot",side=-1,position=Vector3.new(botX,0,botZ),target=botTarget})
  end
  local live=ball.live and now>=introUntil and not draft and not draftDue
  arcade:chaosUpdate(math.min(dt,0.1),now,participants,world,live)
  if live then arcade:chaosStep(math.min(dt,0.1),now,participants,world) end
 end
 local gravityFactor=rematch and 1 or arcade:gravity(now)
 if ball.live and gravityFactor~=(ball.arcadeGravity or 1) then
  ball.flightGravity=(ball.flightGravity or GRAVITY)*gravityFactor/(ball.arcadeGravity or 1)
  ball.arcadeGravity=gravityFactor
 end
 local pickupParticipants={}
 for player,data in pairs(users) do
  if data.side~=0 then table.insert(pickupParticipants,{player=player,side=data.side}) end
 end
 if not paused then powerups:update(now,(now<introUntil or not MatchSetup.abilities(courtVariant)) and {} or pickupParticipants) end
 for p,d in pairs(users) do
  if (rematch and rematch.cinematic and rematch.roster[p]) or (paused and (d.mode=="Practice" or replacementPaused)) then freezePracticePlayer(p); continue end
  local recovered=Rules.recoverStamina(d.stamina,d.staminaRecoveryAt or 0,now,dt)
  p:SetAttribute("SlowFallEnabled",Powerups.slowFall(d.powerups,d.side,d.variant))
  d.stamina=math.min(100,d.stamina+(recovered-d.stamina)*(1+((d.powerups and d.powerups.regen) or 0)))
  local r,h=rootOf(p)
  if r and h and h.Health>0 then
   applyEnvironmentGravity(p,r,environmentGravityScale*gravityFactor)
   local effect=d.powerupRally
   local camper=false
   if ball.live and d.side~=0 and Powerups.has(d.powerups,"kitchenCamper") then
    camper=Powerups.camp(effect,r.Position.Z*d.side,r.Position.X,Rules.KITCHEN,Rules.BASELINE)
   end
   local baseline=Powerups.has(d.powerups,"baselineSentinel") and math.abs(r.Position.Z*d.side-Rules.BASELINE)<=4 and math.abs(r.Position.X)<=Rules.HALF_WIDTH
   p:SetAttribute("BaselineSentinelActive",baseline and d.side~=0)
   -- Client biases only the lateral input. Recover the original input ratio for speed.
   local move=h.MoveDirection
   local original=Vector3.new(baseline and move.X/1.15 or move.X,0,move.Z)
   local lateral=original.Magnitude>0.01 and original.Unit.X or 0
   local movement=(1+(d.powerups.speed or 0)+(d.powerupMatch.speedWins or 0)*0.05)*Powerups.lateralScale(d.powerups,r.Position.Z*d.side,r.Position.X,lateral)*(camper and 1.15 or 1)*(now<effect.burstUntil and 1.75 or 1)*(Comeback.active(comeback,d.side) and Comeback.MOVE or 1)
   movement*=arcade:speed(p,now)
   local recoveryAge=now-(d.divePoseUntil or 0)
   if d.side~=0 and (d.divePoseUntil or 0)>0 and recoveryAge>=0 and recoveryAge<0.18 then
    local progress=recoveryAge/0.18
    movement*=0.45+0.55*progress*progress*(3-2*progress)
   end
   local sliding,slideDirection=false,nil
   if d.side~=0 then
    local triggered
    sliding,slideDirection,triggered=arcade:touch(p,d.side,r.Position,now,h.FloorMaterial~=Enum.Material.Air)
    if triggered then p.Character:SetAttribute("CourtSlipStarted",workspace:GetServerTimeNow()) end
   end
   local stunned=now<effect.stunUntil or sliding
   h.WalkSpeed=(stunned or d.mode=="Spectate" or (d.side~=0 and (now<introUntil or loadoutPending or draft~=nil))) and 0 or (now<d.slowUntil and SLOWED_SPEED or WALK_SPEED)*movement
   p:SetAttribute("PowerupStunned",stunned)
   if stunned then r.AssemblyLinearVelocity=Vector3.new(0,r.AssemblyLinearVelocity.Y,0)+(sliding and slideDirection*16 or Vector3.zero) end
   local face=p.Character:FindFirstChild("PaddleFace")
   local fire=ball.live and Powerups.onFire(d.powerups,effect,ball.shots+1)
   if face then
    Rules.updatePaddle(p.Character)
    face.Size=Vector3.new(1.65,2,0.3)*arcade:reach(p,now)
    face.Material=fire and Enum.Material.Neon or Enum.Material.SmoothPlastic
    face.Color=fire and Color3.fromRGB(255,115,25) or Color3.fromRGB(31,193,180)
   end
   local grounded=h.FloorMaterial~=Enum.Material.Air
   local active={kitchenCamper=camper,baselineSentinel=baseline and math.abs(move.X)>0.1,
    airTime=Powerups.slowFall(d.powerups,d.side,d.variant) and not grounded and now>=(d.divePoseUntil or 0),
    kitchenWarden=Powerups.warden(d.powerups,r.Position.Z*d.side,r.Position.X,Vector3.new(r.AssemblyLinearVelocity.X,0,r.AssemblyLinearVelocity.Z).Magnitude,grounded),
    overcharge=fire,dinkSpecialist=effect.driveReady==true,momentumShift=effect.perfectChain>=3}
   for id,on in pairs(active) do
    if ball.live and on and not (d.powerupActive and d.powerupActive[id]) then activatePowerup(p,id) end
   end
   d.powerupActive=active
   local kitchenFault=Rules.updateKitchen(d,r.Position,grounded,r.AssemblyLinearVelocity,dt)
   if ball.live and d.side~=0 and grounded and math.abs(r.Position.X)<=Rules.HALF_WIDTH+1
    and math.abs(r.Position.Z*d.side-Rules.KITCHEN)<=1 then
    for _,opponent in ipairs(teamPlayers(-d.side)) do
     if Powerups.has(users[opponent].powerups,"lava") then
      if not effect.lava then activatePowerup(opponent,"lava",1.5) end
      effect.lava=true
     end
    end
   end
   if kitchenFault and ball.live then
    point(-d.side,"Kitchen volley fault")
   end
   if d.side~=0 then
    local x,z
    if now<d.diveUntil then
     x=r.Position.X
     z=r.Position.Z
    else
     x=r.Position.X
     z=d.side*math.max(r.Position.Z*d.side,2.5)
    end
    if math.abs(x-r.Position.X)>0.1 or math.abs(z-r.Position.Z)>0.1 or r.Position.Y<(178+HEIGHT) then
     local recovering=r.Position.Y<(178+HEIGHT)
     r.CFrame=CFrame.new(x,math.max(r.Position.Y,(184+HEIGHT)),z)*r.CFrame.Rotation
     if recovering then
      local velocity=r.AssemblyLinearVelocity
      r.AssemblyLinearVelocity=Vector3.new(velocity.X,0,velocity.Z); h.Jump=false
     end
    end
   end
  end
 end
 local hasBot=courtMode=="Practice" and occupant(1)~=nil and occupant(-1)==nil
 partner:show(hasBot)
 if not paused and not draft and not draftDue and not ball.live and not serveReady and now>=nextServe and occupant(1) then prepareServe() end
 if courtMode=="Practice" then
  local key=hasBot and serveReady and servingSide==-1 and serverId==0 and tostring(practiceServeSerial)..":"..tostring(serveX) or nil
  if practice:step(key,dt) then autoBotServe() end
 end
 if not paused and serveReady and serveDeadline and workspace:GetServerTimeNow()>=serveDeadline then
  local server=serverId and Players:GetPlayerByUserId(serverId)
  for player,data in pairs(users) do
   data.serveChargeAt=nil; data.chargeAt=nil
   if player.Character then player.Character:SetAttribute("ShotChargeAt",nil) end
  end
  serveReady=false; serveDeadline=nil
  ball.last=servingSide; ball.shots=0; ball.speed=Rules.servePower(0)
  if server then
   lastHitter[servingSide]=server
   ball.live=true
   feedback:FireClient(server,{grade="SERVE TIMEOUT",offset=1,accuracy=0},"serveTiming")
   point(-servingSide,"Serve timeout")
  else
   -- The practice partner has no human input; only bot serves are automatic.
   ball.speed=Rules.servePower(1)
   local from=Vector3.new(serveX,(184+HEIGHT),servingSide*46)
   launch(from,Rules.serveTarget(nil,servingSide,serveX),false,false,false,0,nil,false,0,{maxVelocity=Rules.MAX_SERVE_VELOCITY})
   banner="BOT SERVE / LET IT BOUNCE"
  end
 end
 if ball.live and not paused then
  accumulator+=math.min(dt,0.1)
  while accumulator>=1/120 and ball.live do
   local step=1/120
   accumulator-=step
   -- Check throughout the dive at the same fixed rate as ball physics.
   for p,d in pairs(users) do
    if d.side~=0 and d.diveUntil and now<d.diveUntil and p.Character==d.diveCharacter then
     local r,h=rootOf(p)
     if r and h and h.Health>0 then tryReturn(p,d,r,now,true) end
    end
   end
   for p,d in pairs(users) do
    if ball.live and d.side~=0 and d.side~=ball.last and Powerups.has(d.powerups,"deflector")
     and not ball.lob and not ball.soft and ball.shots>=2 then
     local r,h=rootOf(p)
     if r and h and h.Health>0 and math.abs(ball.p.Y-r.Position.Y)<=1.5
      and Vector3.new(ball.p.X-r.Position.X,0,ball.p.Z-r.Position.Z).Magnitude<=2.5
      and (r.Position-ball.p):Dot(ball.v)>0 then
      tryReturn(p,d,r,now,true,false,0,"Deflect")
     end
    end
   end
   if not ball.live then break end
   local previous=ball.p
   local curve=ball.curveX or 0
   ball.p+=Vector3.new(0.5*curve*step*step,0,0)
   ball.p,ball.v,ball.g=Rules.advanceFlight(ball.p,ball.v,ball.flightGravity or GRAVITY,step,ball.lob,ball.bounces>0,ball.offensive,ball.last)
   ball.v+=Vector3.new(curve*step,0,0)
   if previous.Z*ball.p.Z<=0 and math.abs(ball.p.X)<21 and ball.p.Y<(184.65+HEIGHT) then
    point(-ball.last,"Net")
   elseif ball.p.Y<=FLOOR then
    ball.curveX=0
    local fraction=math.clamp((previous.Y-FLOOR)/math.max(0.0001,previous.Y-ball.p.Y),0,1)
    local impact=previous:Lerp(ball.p,fraction)
    feedback:FireAllClients({position=impact,speed=ball.speed,onCourt=math.abs(impact.X)<=20.09 and math.abs(impact.Z)<=40.09},"ballBounce")
    if ball.bounces==0 and (math.abs(impact.X)>20.09 or math.abs(impact.Z)>40.09) then
     ball.outLanding=Vector3.new(impact.X,FLOOR,impact.Z)
    end
    if ball.bounces>=1 then
     point(ball.last,"Double bounce")
    elseif ball.shots==0 and not Rules.serveLandingValid(ball.p,servingSide,serveX) then
     point(-servingSide,"Serve fault: land in the diagonal service court")
    elseif math.abs(ball.p.X)>20.09 or math.abs(ball.p.Z)>40.09 then
     point(-ball.last,"Out")
    elseif ball.p.Z*ball.last>0 then
     point(-ball.last,"Short return")
    else
     local hitter=ball.hitter and Players:GetPlayerByUserId(ball.hitter)
     local hitterData=hitter and users[hitter]
     if hitterData then
      if Powerups.has(hitterData.powerups,"dinkSpecialist") and ball.soft=="dink" then
       Powerups.dink(hitterData.powerupRally,Rules.inKitchen(impact))
       if Rules.inKitchen(impact) then activatePowerup(hitter,"dinkSpecialist") end
      end
      if ball.atp then
       activatePowerup(hitter,"atpAssassin",1.2)
       for _,opponent in ipairs(teamPlayers(-ball.last)) do
        local enemy=users[opponent]
        enemy.stamina=math.max(0,enemy.stamina-30*(enemy.powerupRally.lava and 2 or 1))
        enemy.staminaRecoveryAt=now+Rules.STAMINA_RECOVERY_DELAY
       end
       tell(hitter,"ATP CRITICAL! / -30% STAMINA","perfect")
      end
     end
     ball.bounces+=1
     if ball.bounces>=2 then point(ball.last,"Double bounce")
     else
      ball.p=Vector3.new(ball.p.X,FLOOR,ball.p.Z)
      ball.v=Rules.bounceVelocity(ball.v,ball.lob)
      local spinScale=Powerups.bounceScale(ball.spin,ball.sliceBoost)
      -- An ignited receiver negates incoming spin before the bounce.
      for _,receiver in ipairs(teamPlayers(-ball.last)) do
       local data=users[receiver]
       if Powerups.onFire(data.powerups,data.powerupRally,ball.shots+1) then spinScale=1 end
      end
      ball.v=Vector3.new(ball.v.X,ball.v.Y*spinScale,ball.v.Z)
      ball.g=(ball.flightGravity or GRAVITY)*(ball.lob and Rules.LOB_GRAVITY_SCALE or 1)*(ball.offensive and 1.8 or 1)
      ball.bounceAt=now
      ball.bouncePoint=ball.p
     end
    end
   elseif ball.p.Y<(170+HEIGHT) then
    point(ball.bounces>0 and ball.last or -ball.last,"Rally over")
   end
  end
 else accumulator=0 end
 botMoving=false
 if hasBot and ball.live and not paused then
  local config=PracticeSession.Profiles[practice.difficulty]
  if botShotId~=ball.shotId then
   botShotId=ball.shotId
   botReactAt=now+botRandom:NextNumber(config.reactionMin,config.reactionMax)
   botThinkAt=botReactAt; botAttempted=false
   botError=Vector3.new(botRandom:NextNumber(-config.errorX,config.errorX),0,botRandom:NextNumber(-config.errorZ,config.errorZ))
  end
  -- Read the flight periodically instead of following its exact landing every frame.
  if now>=botThinkAt then
   botThinkAt=now+config.think
   if ball.last==1 then
    local predicted=landing()
    botTarget=Vector3.new(math.clamp(predicted.X+botError.X,-30,30),0,
     math.clamp(predicted.Z-3+botError.Z,-Rules.BACK_LIMIT,-2.5))
   else botTarget=Vector3.new(0,0,-28) end
  end
  local delta=botTarget-Vector3.new(botX,0,botZ)
  local move=math.min(delta.Magnitude,math.min(dt,0.1)*(now<botSlowUntil and SLOWED_SPEED or config.move)*(Comeback.active(comeback,-1) and Comeback.MOVE or 1)*arcade:speed("PracticeBot",now))
  local receiving=ball.last==1 and ball.p.Z<0
  local botSliding,slideDirection=arcade:touch("PracticeBot",-1,Vector3.new(botX,(184+HEIGHT),botZ),now,receiving)
  if botSliding then
   local drift=math.min(dt,0.1)*7
   botX=math.clamp(botX+slideDirection.X*drift,-30,30)
   botZ=math.clamp(botZ+slideDirection.Z*drift,-Rules.BACK_LIMIT,-2.5)
  end
  if now<botStunUntil or botSliding then move=0 end
  botMoving=move>0.01
  botStride+=move*0.65
  if delta.Magnitude>0.01 then botX+=delta.Unit.X*move; botZ+=delta.Unit.Z*move end
  local rootPosition=Vector3.new(botX,(184+HEIGHT),botZ)
  local rootFrame=CFrame.lookAt(rootPosition,rootPosition+Vector3.new(0,0,1))
  local center=Vector3.new(botX,(184.5+HEIGHT),botZ+1)
  local distance=(ball.p-center).Magnitude
  if not botSliding and ball.last==1 and now>=botReactAt and now>=botSwingAt and not botAttempted
   and ball.p.Z< -2 and distance<6.5*(Comeback.active(comeback,-1) and Comeback.HIT or 1)*arcade:reach("PracticeBot",now) and Rules.contactInFront(ball.p,rootFrame)
   and ball.p.Y<(188+HEIGHT) and (ball.v.Y<0 or ball.bounces>0)
   and not Rules.returnFault(ball.bounces,ball.shots,Rules.kitchenHitFault(rootPosition,true,false)) then
   -- One attempt per incoming shot: a whiff cannot be retried on the next frame.
   botAttempted=true; botSwingAt=now+0.28
   local pressure=math.clamp((ball.speed-1)*0.15+(distance/6.5)*0.08,0,0.18)
   if ball.deadly then
    point(ball.last,"Unreturnable paddle strike")
   elseif botRandom:NextNumber()>=config.miss+pressure then
    if ball.bounces==0 and ball.soft=="dink" and ball.hitter then
     local prior=Players:GetPlayerByUserId(ball.hitter)
     if prior and users[prior] then Powerups.dink(users[prior].powerupRally,false) end
    end
    local clean=perfect(now) and distance<=Rules.PERFECT_RANGE and botRandom:NextNumber()<config.clean
    local _,timeToBounce=landing()
    local quality=Rules.shotQuality(clean,timeToBounce,now-ball.bounceAt)
    if clean then ball.perfects+=1 end
    ball.speed=Rules.returnSpeed(ball.speed,clean,false)
    ball.last=-1; ball.shots+=1
    local targetX=botRandom:NextNumber(-config.width,config.width)
    local targetZ=botRandom:NextNumber(config.depthMin,config.depthMax)
    if botRandom:NextNumber()<config.wide+pressure*0.3 then
     targetX=(targetX<0 and -1 or 1)*botRandom:NextNumber(21,25)
    end
    launch(ball.p,Vector3.new(targetX,FLOOR,targetZ),false,quality=="lob",false,0,nil,quality=="net",0,{clean=clean,speedMultiplier=config.speed*(Comeback.active(comeback,-1) and Comeback.HIT or 1)})
    feedback:FireAllClients({userId=0,text=clean and "PERFECT!" or "LOB RETURN",tone=clean and "good" or "neutral"},"playerText")
   end
  end
 end
 local botSlip=arcade:effect("PracticeBot","slide",now)
 local stumble=botSlip and math.sin(now*14) or 0
 if hasBot then
  local swing=math.sin(math.pi*math.clamp((botSwingAt-now)/0.28,0,1))
  partner:pose(Vector3.new(botX,181.24+HEIGHT,botZ),botMoving and math.sin(botStride) or 0,stumble,swing,arcade:reach("PracticeBot",now))
 end
 if serveReady and not paused then
  local server=serverId and Players:GetPlayerByUserId(serverId)
  ball.p=Rules.heldBallPosition(server and server.Character or (hasBot and bot)) or ball.p
 end
 broadcast+=dt
 if broadcast>=0.05 then
  broadcast=0
  local target,t=landing()
  if ball.live and now-ball.bounceAt<=0.28 and ball.bouncePoint then
   target=ball.bouncePoint; t=0
  end
  for p,d in pairs(users) do
   local practiceState=d.mode=="Practice" and practice:snapshot() or nil
   if practiceState then practiceState.draftRemaining=draft and math.max(0,draft.endsAt-now) or nil end
   local hidden,glitch,heavy=Powerups.tracking(d.side~=0 and d.side~=ball.last,ball.live,now,ball.trackingHiddenUntil,ball.trackingGlitchUntil,ball.heavy,ball.p.Z*ball.last>0)
   local viewPosition,viewVelocity=ball.p,ball.v
   if heavy and ball.launchPosition then
    local scale=math.max(1,ball.speed*(ball.shotMultiplier or 1))
    local age=(now-ball.launchedAt)/scale
    viewPosition,viewVelocity=Rules.advanceFlight(ball.launchPosition,ball.launchVelocity,ball.flightGravity or GRAVITY,age,ball.lob,false,ball.offensive,ball.last)
    viewVelocity/=scale
   end
   local activeEffects={}
   for id,on in pairs(d.powerupActive or {}) do if ball.live and on and Powerups.has(d.powerups,id) then activeEffects[id]=true end end
   for id,untilTime in pairs(d.powerupPulses or {}) do if now<untilTime then activeEffects[id]=true end end
   if ball.live then
    if (d.powerupMatch.reachStacks or 0)>0 then activeEffects.vampiricReach=true end
    if (d.powerupMatch.speedWins or 0)>0 then activeEffects.terminalVelocity=true end
    if Powerups.has(d.powerups,"lava") then
     for _,opponent in ipairs(teamPlayers(-d.side)) do if users[opponent].powerupRally.lava then activeEffects.lava=true end end
    end
   end
   for _,id in ipairs({"carbonFiber","perfectVision","phantom"}) do if ball.live and Powerups.has(d.powerups,id) then activeEffects[id]=true end end
   local auraTier=0
   if courtVariant=="Chaos" and d.side~=0 and ball.live then
    for id,level in pairs(arcade:data(p).levels) do activeEffects[id]=true; auraTier=math.max(auraTier,math.ceil(level/2)) end
   end
   for _,card in ipairs(Powerups.catalog) do if activeEffects[card.id] then auraTier=math.max(auraTier,card.tier) end end
   if ball.live and d.side~=0 then
    for _,stat in ipairs({"speed","regen","reach","dive"}) do if (d.powerups[stat] or 0)>0 then auraTier=math.max(auraTier,1) end end
   end
   p:SetAttribute("ActivePowerupTier",ball.live and d.side~=0 and auraTier or 0)
   p:SetAttribute("ComebackBoost",Comeback.active(comeback,d.side))
   state:FireClient(p,{
    matchSessionId=p:GetAttribute("MatchSessionId"),
    practice=practiceState,practicePaused=paused,practiceBotSlipping=hasBot and botSlip,
    arcade=d.side~=0 and (courtVariant=="Arcade" or courtVariant=="Chaos") and arcade:snapshot(p,now) or nil,curveX=ball.curveX,
    comeback=Comeback.active(comeback,d.side),
    powerupEffects=activeEffects,powerupProgress={tension=d.powerupRally.tension,perfectChain=d.powerupRally.perfectChain,
     reachStacks=d.powerupMatch.reachStacks or 0,speedWins=d.powerupMatch.speedWins or 0,secondServeUsed=d.powerupMatch.secondServeUsed==true},
    matchIntro=d.side~=0 and now<introUntil and matchIntro or nil,
    matchEnding=rematch and rematch.roster[p] and rematch.cinematic or nil,
    rematch=rematch and not rematch.cinematic and rematch.roster[p] and {id=rematch.id,endsAt=rematch.endsAt,accepted=rematch.accepted[p]==true} or nil,
    trackingHidden=hidden,trackingGlitch=glitch,heavy=heavy,visualRate=heavy and 1/math.max(1,ball.speed*(ball.shotMultiplier or 1)) or 1,
    offensive=ball.offensive,decoyLanding=glitch and target+Vector3.new(target.X>0 and -6 or 6,0,3) or nil,
    outLanding=ball.outLanding,p=viewPosition,v=viewVelocity,g=ball.g,flightGravity=ball.flightGravity or GRAVITY,lob=ball.lob,live=ball.live,landing=target,eta=t,
    slammable=ball.live and ball.slamLob,shotId=ball.shotId,slamReady=slamReady(p,d,now),
    green=ball.live and perfect(now,d),last=ball.last,bounces=ball.bounces,
    perfects=ball.perfects,speed=ball.speed*(ball.live and ball.shotMultiplier or 1),score=score,banner=banner,
    serveReady=serveReady,servingSide=servingSide,serveX=serveX,serverId=serverId,receiverId=receiverId,serverNumber=rotation.number,
    serverName=(serverId and Players:GetPlayerByUserId(serverId) and Players:GetPlayerByUserId(serverId).DisplayName) or "Practice Partner",
    serveDeadline=serveDeadline,serveRemaining=serveDeadline and math.max(0,serveDeadline-workspace:GetServerTimeNow()) or 0,
    canServe=not paused and Rules.canServe(p.UserId,serverId,serveReady),
    mustBounce=ball.live and ball.shots<2 and ball.bounces==0,
    powerupStatus=ball.live and (Powerups.onFire(d.powerups,d.powerupRally,ball.shots+1) and "ON FIRE"
     or now<d.powerupRally.stunUntil and "STUNNED" or d.powerupRally.lava and "KITCHEN IS LAVA / 2x DRAIN"
     or d.powerupRally.perfectChain>=3 and Powerups.has(d.powerups,"momentumShift") and "MOMENTUM SHIFT READY"
     or d.powerupRally.driveReady and "TENSION READY / BASELINE DRIVE" or "") or "",
    side=d.side,bot=hasBot,stamina=d.stamina,dive=math.max(0,d.diveAt-now),
    diveReadyAt=workspace:GetServerTimeNow()+math.max(0,d.diveAt-now),
    homeName=teamName(1),awayName=teamName(-1),
    power=math.max(0,d.powerAt-now),slow=math.max(0,d.slowAt-now),
    armed=math.max(0,d.powerUntil-now),slowed=math.max(0,d.slowUntil-now)
   })
  end
 end
end)

local api={}
function api:cancelRematch(player,disconnecting)
 if not rematch or not rematch.roster[player] then return false end
 if rematch.cinematic then
  rematch.departed[player]=true
  for member in pairs(rematch.roster) do
   if not rematch.departed[member] then return "cinematic" end
  end
 end
 declineRematch(disconnecting and player or nil)
 return true
end
function api:voteRematch(player,id,choice,sessionId)
 local vote=rematch
 if not vote or vote.cinematic or vote.id~=id or not vote.roster[player] or sessionId~=player:GetAttribute("MatchSessionId") then return end
 if workspace:GetServerTimeNow()>=vote.endsAt or choice=="Leave" then
  declineRematch()
  return
 end
 if choice~="PlayAgain" or vote.accepted[player] then return end
 vote.accepted[player]=true
 for member in pairs(vote.roster) do
  if member.Parent~=Players or context.owner(member)~=context.id then
   declineRematch()
   return
  end
  if not vote.accepted[member] then return end
 end
 rematch=nil
 rotation:reset()
 score=rotation.score
 table.clear(lastHitter)
 for member in pairs(vote.roster) do
  local data=users[member]
  data.stamina=100; data.staminaRecoveryAt=0; data.diveAt=0; data.diveHeld=false
  data.powerAt=0; data.powerUntil=0; data.slowAt=0; data.slowUntil=0
  data.chargeShotAt=nil; data.chargeCooldownBlocked=nil; data.serveChargeAt=nil
  data.lastSwing=0; data.lastInput=0
  if member.Character then
   member.Character:SetAttribute("HitReadyAt",0)
   member.Character:SetAttribute("ChargedShotReadyAt",0)
  end
  advanceMatchSession(member)
  member:SetAttribute("MatchPreparing",true)
  if member.Character then member.Character:SetAttribute("PaddleUpSpawnSession",member:GetAttribute("MatchSessionId")) end
 end
 botSlowUntil=0; botStunUntil=0; botReactAt=0; botThinkAt=0; botSwingAt=0
 rosterChanged(false,true)
end
function api:prepareMap(map)
 environments:prepare(map)
end
function api:pauseReplacement(paused)
 if replacementPaused==paused then return end
 replacementPaused=paused
 for p,d in pairs(users) do
  p:SetAttribute("MatchPaused",paused)
  if paused and d.side~=0 then freezePracticePlayer(p) end
 end
 if not paused then
  releasePracticePlayers()
  -- Roster changes prepare a fresh serve through the existing serving logic.
  nextServe=math.max(nextServe,os.clock()+1)
 end
end
function api:replace(player,mode,variant,map,modifier,seat)
 if not replacementPaused or not users[player] or users[player].side~=0 or not seat
  or (seat.side~=1 and seat.side~=-1) or (seat.slot~=1 and seat.slot~=2) then return false end
 for _,d in pairs(users) do if d.side==seat.side and d.slot==seat.slot then return false end end
 connectSession(player,mode,variant,map,modifier,seat)
 if users[player].side~=seat.side then return false end
 player:SetAttribute("MatchPaused",true)
 if player.Character then freezePracticePlayer(player) end
 return true
end
function api:add(player) addPlayer(player) end
function api:enter(player,mode,variant,map,modifier,elevatorEntry)
 connectSession(player,mode,variant,map,modifier,nil,elevatorEntry)
 return users[player] and users[player].mode==mode
end
function api:remove(player)
 if not users[player] then return end
 Spectator.leave(player)
 leaveCourt(player)
 if draft then draft.offers[player]=nil end
 introReady[player]=nil
 for side,hitter in pairs(lastHitter) do if hitter==player then lastHitter[side]=nil end end
 local root=player.Character and player.Character:FindFirstChild("HumanoidRootPart")
 if root and practiceRoots[root] then
  local saved=practiceRoots[root]; root.Anchored=saved.anchored
  if saved.humanoid.Parent then saved.humanoid.JumpPower=saved.jumpPower; saved.humanoid.JumpHeight=saved.jumpHeight end
  practiceRoots[root]=nil
 end
 player:SetAttribute("MatchPaused",false)
 player:SetAttribute("CourtSlot",nil)
 player:SetAttribute("PracticePaused",false)
 player:SetAttribute("PowerupDraftOpen",false)
 player:SetAttribute("PowerupStunned",false)
 player:SetAttribute("ComebackBoost",false)
 player:SetAttribute("ActivePowerupTier",0)
 powerupRemote:FireClient(player,{kind="reset"})
 users[player]=nil
 for _,connection in ipairs(playerConnections[player] or {}) do connection:Disconnect() end
 playerConnections[player]=nil
end
function api:empty() return courtMode==nil end
function api:destroy()
 if stopped then return end
 local roster={}; for player in pairs(users) do table.insert(roster,player) end
 for _,player in ipairs(roster) do self:remove(player) end
 stopped=true
 for _,connection in ipairs(connections) do connection:Disconnect() end
 arcade:reset(); powerups:reset(); bot:Destroy(); environments:destroy()
end
return api
end
return CourtSession
