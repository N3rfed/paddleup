-- Execute the actual server force helpers against a detached character.
return function(source,Maps,Arcade)
 local first=assert(source:find("local function clearEnvironmentGravity(",1,true))
 local last=assert(source:find("local rotation=",first,true))
 local character=Instance.new("Model")
 local root=Instance.new("Part"); root.Name="HumanoidRootPart"; root.Parent=character
 local player={Character=character,attributes={}}
 function player:SetAttribute(name,value) self.attributes[name]=value end
 local users={[player]={side=1}}
 local environment=setmetatable({users=users},{__index=getfenv()})
 local loader=assert(loadstring(source:sub(first,last-1).."\nreturn applyEnvironmentGravity"))
 setfenv(loader,environment)
 local apply=loader()
 local ok,result=pcall(function()
  local rooftop=Maps.gravityScale("Rooftop","None")
  local moon=Maps.gravityScale("Moon","None")
  assert(rooftop==1 and moon==0.9)
  local engine=Arcade.new(); engine:reset()
  local zeroG={{id="zeroG"}}
  engine:choose(player,zeroG,"zeroG",0); engine:activate(player,1,0,1,{},root,nil)
  for _,id in ipairs({"Moon","Rooftop"}) do
   local base=Maps.gravityScale(id,"LowGravity")
   apply(player,root,base*engine:gravity(1))
   assert(math.abs(root.EnvironmentGravity.Force.Y-root.AssemblyMass*workspace.Gravity*(1-base*0.4))<0.01)
   apply(player,root,base*engine:gravity(8))
   assert(player.attributes.CourtGravityScale==base,"Temporary expiry restores the map and voted modifier")
  end
  local high=Arcade.new({NextInteger=function(_,minimum,maximum) return math.clamp(6,minimum,maximum) end})
  for _,id in ipairs({"Rooftop","Moon"}) do
   high:reset()
   local base=Maps.gravityScale(id,"None")
   apply(player,root,base)
   assert((player.attributes.CourtGravityScale or 1)==base)
   local event=assert(high:chaosStep(4,10,{{player=player,side=1}}))
   assert(event.name=="HIGH GRAVITY")
   apply(player,root,base*high:gravity(10))
   local force=assert(root:FindFirstChild("EnvironmentGravity"))
   assert(force.Force.Y<0 and math.abs(force.Force.Y-root.AssemblyMass*workspace.Gravity*(1-base*1.25))<0.01)
   high.zeroUntil=12
   assert(high:gravity(11)==0.5,"High gravity scales the existing strongest low multiplier")
   apply(player,root,base*high:gravity(18))
   assert((player.attributes.CourtGravityScale or 1)==base,"Expiration restores the selected map")
  end
  high:reset()
  assert(high:gravity(10)==1,"Reset clears temporary events before the next match")
  apply(player,root,0.5)
  local force=assert(root:FindFirstChild("EnvironmentGravity"))
  assert(force.Attachment0.Parent==root and force.ApplyAtCenterOfMass,"Force belongs to the character")
  assert(math.abs(force.Force.Y-root.AssemblyMass*workspace.Gravity*0.5)<0.01,"Half gravity lift")
  apply(player,root,0.5)
  assert(root:FindFirstChild("EnvironmentGravity")==force and #root:GetChildren()==2,"Repeated updates reuse the force")
  users[player].side=0; apply(player,root,0.5)
  assert(#root:GetChildren()==0,"Lobby and spectator players retain normal gravity")
  users[player].side=1; apply(player,root,moon)
  apply(player,root,rooftop)
  assert(#root:GetChildren()==0,"Disabling the modifier removes force and attachment")
  return "Court force, reuse, lobby/spectator isolation, and cleanup passed"
 end)
 character:Destroy()
 assert(ok,result)
 return result
end
