"use strict";

const config = window.CAFE_CONFIG ?? {};
const configured = /^https:\/\/[a-z0-9-]+\.supabase\.co$/i.test(config.supabaseUrl ?? "") &&
  /^(sb_publishable_[\w-]+|eyJ[\w.-]+)$/.test(config.publishableKey ?? "");
const invite = new URLSearchParams(location.hash.slice(1)).get("room");
const validId = value => /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(value ?? "");
const shared = {mode:invite!==null?"guest":null, room:null, participant:null, revision:0, name:"", session:null, before:null, busy:false, refreshing:false};
const panel = $("shared-panel");
const actions = $("shared-actions");
const roomStorage = config.supabaseUrl + ":active-room";
const sessionStorageKey = config.supabaseUrl + ":manager-session";

function stored(key, storage) {
  try {return storage().getItem(key);} catch {return null;}
}

function storeShared(key, value, storage) {
  try {
    if(value===null) storage().removeItem(key);
    else storage().setItem(key,value);
    return true;
  } catch {return false;}
}

function sharedStatus(message) {
  $("shared-status").textContent=message;
}

async function service(path, body, token) {
  const headers={"apikey":config.publishableKey,"Content-Type":"application/json"};
  if(token) headers.Authorization="Bearer "+token;
  const response=await fetch(config.supabaseUrl+path,{
    method:"POST",headers,body:JSON.stringify(body),cache:"no-store",signal:AbortSignal.timeout(12000)
  });
  const data=await response.json().catch(()=>null);
  if(!response.ok) throw new Error(data?.message || data?.msg || data?.error_description || "주문 서버에 연결하지 못했습니다.");
  return data;
}

function rememberSession(session) {
  shared.session=session;
  storeShared(sessionStorageKey,session?JSON.stringify(session):null,()=>sessionStorage);
}

let tokenRefresh=null;
async function accessToken() {
  if(!shared.session) throw new Error("담당자로 로그인하세요.");
  if(shared.session.expires_at*1000>Date.now()+45000) return shared.session.access_token;
  tokenRefresh ??= service("/auth/v1/token?grant_type=refresh_token",{refresh_token:shared.session.refresh_token})
    .then(data=>{rememberSession(data);return data.access_token;})
    .finally(()=>{tokenRefresh=null;});
  return tokenRefresh;
}

async function rpc(name, params={}, manager=false) {
  return service("/rest/v1/rpc/cafe_"+name,params,manager?await accessToken():null);
}

async function runShared(operation) {
  if(shared.busy) return;
  shared.busy=true;
  try {await operation();}
  catch(error) {
    sharedStatus(error.message);
    if($("modal").open) $("modal-status").textContent=error.message;
  } finally {shared.busy=false;}
}

function asyncDialog(title, fields, label, handler) {
  modal(title,fields,label,()=>false);
  $("modal-form").onsubmit=event=>{
    event.preventDefault();
    runShared(async()=>{
      await handler();
      if($("modal").open) $("modal").close();
    });
  };
}

function shopRoomLink(id) {
  return location.href.split("#")[0].split("?")[0]+"#room="+id;
}

function menuFromRoom(room, saved) {
  const items=room.menu.map(row=>({name:row.name,category:row.category,preset:true,options:[],qty:0}));
  for(const row of saved?.items ?? []) {
    const match=items.find(item=>itemKey(item.name,item.options)===itemKey(row.name,row.options));
    if(match) match.qty=row.qty;
    else items.push({...row,preset:false});
  }
  return items;
}

function bindRoom(room, saved) {
  if(!shops[room.shop_id]) throw new Error("이 카페를 표시할 수 없습니다. 앱을 새로고침하세요.");
  if(!shared.before) shared.before={order:db.order,selected:db.selected};
  shared.room=room;
  shared.revision=saved?.revision ?? 0;
  shared.name=saved?.name ?? "";
  db.order={shop:room.shop_id,status:"open",hasStoreMenus:true,rows:menuFromRoom(room,saved)};
  render();
}

function backToLocal() {
  if(shared.before) {
    db.order=shared.before.order;
    db.selected=shared.before.selected;
  }
  Object.assign(shared,{room:null,before:null,mode:null,revision:0});
  storeShared(roomStorage,null,()=>sessionStorage);
  $("shared-summary").hidden=true;
  render();
}

function updateSharedControls() {
  const room=shared.room;
  const guest=shared.mode==="guest";
  const closed=room && (room.closed || Date.now()>=Date.parse(room.closes_at));
  document.body.classList.toggle("guest-wait",guest&&!room);
  document.body.classList.toggle("guest-room",guest);
  document.body.classList.toggle("shared-closed",Boolean(closed));
  if(guest || room) {
    $("availability").hidden=true;
    $("cancel-order").hidden=true;
  } else $("availability").hidden=false;
  if(room) {
    $("review").textContent=guest?"주문 제출":"받아 적은 주문 반영";
    $("review").disabled=Boolean(closed) || (!selectedRows().length && shared.revision===0);
    $("state").textContent=closed?"마감":"접수 중";
    $("state").classList.toggle("live",!closed);
    $("tray-label").textContent=guest?"내 주문 수량":"받아 적은 수량";
  }
}

function linkDialog(title, value, multiline=false) {
  const output=node(multiline?"textarea":"input");
  output.value=value;
  output.readOnly=true;
  if(multiline) output.rows=10;
  modal(title,[field(multiline?"매장에 전달할 내용":"직원용 주문 링크",output)],null);
  $("modal-actions").append(button("복사",async()=>{
    try {await navigator.clipboard.writeText(value); $("modal-status").textContent="복사했습니다.";}
    catch {output.focus();output.select();$("modal-status").textContent="선택된 내용을 복사하세요.";}
  },"action primary"));
}

function managerLogin() {
  const email=input("email"), password=input("password");
  email.autocomplete="username";
  password.autocomplete="current-password";
  asyncDialog("담당자 로그인",[field("이메일",email),field("비밀번호",password)],"로그인",async()=>{
    const session=await service("/auth/v1/token?grant_type=password",{email:email.value.trim(),password:password.value});
    rememberSession(session);
    try {await showManagerHome();}
    catch(error){rememberSession(null);throw error;}
  });
}

async function showManagerHome() {
  const rooms=await rpc("manager_rooms",{},true);
  $("shared-heading").textContent="공유 주문방";
  sharedStatus("아래에서 카페를 선택한 후 새 주문방을 열 수 있습니다.");
  actions.replaceChildren(
    button("새 주문방",newRoom,"action primary"),
    button("담당자 추가",addManager,"action outline"),
    button("로그아웃",()=>{rememberSession(null);backToLocal();showSignedOut();},"action outline")
  );
  $("shared-rooms").replaceChildren(...rooms.map(room=>button(
    room.shop_name+" · "+shortDate(new Date(room.created_at))+(room.closed?" · 마감":" · 접수 중"),
    ()=>runShared(()=>enterManagerRoom(room.id)),"action outline"
  )));
}

function managerSignup() {
  const email=input("email"), password=input("password");
  email.autocomplete="username";
  password.autocomplete="new-password";
  asyncDialog("담당자 가입",[
    node("p","가입 후 기존 담당자가 이메일을 담당자로 추가하면 로그인할 수 있습니다.","muted"),
    field("이메일",email),field("비밀번호 (6자 이상)",password)
  ],"가입",async()=>{
    await service("/auth/v1/signup",{email:email.value.trim(),password:password.value});
    sharedStatus("가입했습니다. 기존 담당자에게 이메일 등록을 요청하세요.");
  });
}

function addManager() {
  const email=input("email");
  asyncDialog("담당자 추가",[
    node("p","이미 가입한 담당자의 이메일을 입력하세요.","muted"),
    field("담당자 이메일",email)
  ],"추가",async()=>{
    await rpc("add_manager",{p_email:email.value.trim()},true);
    sharedStatus("담당자를 추가했습니다.");
  });
}

function showSignedOut() {
  $("shared-heading").textContent="공유 주문방";
  $("shared-rooms").replaceChildren();
  actions.replaceChildren(
    button("담당자 로그인",managerLogin,"action primary"),
    button("담당자 가입",managerSignup,"action outline")
  );
  sharedStatus("직원 주문 링크를 만들고 받은 주문을 취합합니다.");
}

function newRoom() {
  const shop=selectedShop(), minutes=input("number","30",5,1440);
  minutes.step="1";
  asyncDialog("공유 주문방 만들기",[
    node("p",shops[shop][0],"muted"),field("몇 분 후 마감할까요?",minutes)
  ],"주문방 열기",async()=>{
    const id=await rpc("create_room",{
      p_shop_id:shop,p_shop_name:shops[shop][0],p_menu:menuRows(shop).map(({name,category})=>({name,category})),
      p_options:db.settings[shop] ?? {},p_minutes:Number(minutes.value)
    },true);
    await enterManagerRoom(id);
  });
}

async function enterManagerRoom(id) {
  const room=await rpc("manager_room",{p_room:id},true);
  shared.mode="manager";
  bindRoom(room,room.orders.find(order=>order.mine));
  storeShared(roomStorage,id,()=>sessionStorage);
  $("shared-rooms").replaceChildren();
  $("shared-heading").textContent="받은 주문";
  actions.replaceChildren(
    button("직원 링크",()=>linkDialog("직원 주문 링크",shopRoomLink(id)),"action primary"),
    button("주문 내용 복사",()=>linkDialog("매장 주문 내용",managerMessage(),true),"action outline"),
    button("방 목록",()=>runShared(async()=>{backToLocal();await showManagerHome();}),"action outline")
  );
  const closeRoom=button("접수 마감",()=>{
    asyncDialog("이 주문방을 마감할까요?",[node("p","마감 후에는 직원과 담당자 모두 주문을 변경할 수 없습니다.")],"마감",async()=>{
      await rpc("close_room",{p_room:id},true);
      await refreshManager();
    });
  },"action outline");
  closeRoom.id="shared-close-room";
  actions.append(closeRoom);
  renderInbox();
}

function aggregated(orders) {
  const totals=new Map();
  for(const order of orders) {
    for(const item of order.items) {
      const key=itemKey(item.name,item.options);
      if(!totals.has(key)) totals.set(key,{...item,qty:0});
      totals.get(key).qty+=item.qty;
    }
  }
  return [...totals.values()];
}

function managerMessage() {
  const {shop_name,orders}=shared.room;
  const items=aggregated(orders);
  return [shop_name,...items.map(item=>rowLabel(item)+" × "+item.qty+"잔"),
    "총 "+items.reduce((sum,item)=>sum+item.qty,0)+"잔"].join("\n");
}

function renderInbox() {
  const room=shared.room;
  const orders=room.orders.filter(order=>order.items.length);
  const items=aggregated(orders);
  $("shared-summary").hidden=false;
  $("shared-totals").replaceChildren(...items.map(item=>node("li",rowLabel(item)+" × "+item.qty+"잔")));
  $("shared-orders").replaceChildren(...orders.map(order=>node("li",order.name+" · "+
    order.items.map(item=>rowLabel(item)+" × "+item.qty+"잔").join(" / "))));
  $("shared-total-label").textContent="전체 "+items.reduce((sum,item)=>sum+item.qty,0)+"잔 · 직원 "+
    orders.filter(order=>!order.manual).length+"건"+(orders.some(order=>order.manual)?" · 담당자 입력 포함":"");
  $("shared-close-room").hidden=room.closed;
  sharedStatus(room.closed?"마감된 주문입니다.":"마감 "+shortDate(new Date(room.closes_at))+" · 받은 주문이 자동 갱신됩니다.");
  updateSharedControls();
}

async function refreshManager() {
  if(shared.refreshing) return;
  const id=shared.room.id;
  shared.refreshing=true;
  try {
    const room=await rpc("manager_room",{p_room:id},true);
    if(shared.mode!=="manager" || shared.room?.id!==id) return;
    shared.room=room;
    renderInbox();
  } finally {shared.refreshing=false;}
}

function sharedReview() {
  const guest=shared.mode==="guest";
  const rows=selectedRows().map(({name,category,options,qty})=>({name,category,options,qty}));
  if(!rows.length && !shared.revision) return;
  const name=input("text",shared.name);
  name.maxLength=40;
  name.autocomplete="name";
  const summary=node("p",rows.length?rows.map(row=>rowLabel(row)+" "+row.qty+"잔").join(" / "):"제출하면 기존 주문이 취소됩니다.","muted");
  asyncDialog(guest?"내 주문 확인":"받아 적은 주문 확인",
    guest?[field("이름",name),summary]:[summary],rows.length?"반영하기":"주문 취소",async()=>{
      if(guest && !name.value.trim()) throw new Error("이름을 입력하세요.");
      const revision=await rpc("save_order",{
        p_room:shared.room.id,p_participant:guest?shared.participant:null,p_name:guest?name.value.trim():"담당자 직접 입력",
        p_items:rows,p_revision:shared.revision,p_manual:!guest
      },!guest);
      shared.revision=revision;
      shared.name=name.value.trim();
      render();
      if(guest) sharedStatus(rows.length?"주문이 제출됐습니다. 마감 전까지 수정할 수 있습니다.":"주문이 취소됐습니다.");
      else {
        try {await refreshManager();} catch {sharedStatus("입력을 저장했습니다. 잠시 후 집계를 다시 불러옵니다.");}
      }
      notice(rows.length?"주문이 반영됐습니다.":"주문이 취소됐습니다.");
    });
}

async function initializeGuest() {
  if(!validId(invite)) throw new Error("주문 링크를 다시 확인하세요.");
  if(!configured) throw new Error("공유 주문 서버가 아직 연결되지 않았습니다.");
  const key=config.supabaseUrl+":guest:"+invite;
  const previous=stored(key,()=>localStorage);
  shared.participant=validId(previous)?previous:crypto.randomUUID();
  const remembered=storeShared(key,shared.participant,()=>localStorage);
  const room=await rpc("room",{p_room:invite,p_participant:shared.participant});
  bindRoom(room,room.own_order);
  $("shared-heading").textContent=room.shop_name+" 주문";
  if(room.closed) sharedStatus("마감된 주문방입니다.");
  else sharedStatus("마감 "+shortDate(new Date(room.closes_at))+
    (remembered?" · 메뉴를 담아 주문을 제출하세요.":" · 주문 수정은 이 화면에서만 가능합니다."));
}

async function initializeShared() {
  if(shared.mode==="guest") {
    updateSharedControls();
    await initializeGuest();
    return;
  }
  if(!configured) {
    sharedStatus("공유 주문 서버를 연결하면 이 화면에서 직원용 링크를 만들 수 있습니다.");
    return;
  }
  const saved=stored(sessionStorageKey,()=>sessionStorage);
  if(saved) {
    try {
      shared.session=JSON.parse(saved);
      const id=stored(roomStorage,()=>sessionStorage);
      if(validId(id)) await enterManagerRoom(id);
      else await showManagerHome();
      return;
    } catch {rememberSession(null);}
  }
  showSignedOut();
}

runShared(initializeShared);
setInterval(()=>{
  if(shared.mode==="manager" && !document.hidden && !shared.busy) {
    refreshManager().catch(()=>sharedStatus("연결을 다시 확인하고 있습니다."));
  } else if(shared.mode==="guest" && shared.room) updateSharedControls();
},5000);
