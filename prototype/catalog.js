/* ---------- Catalog: researched flavor lists (Dec 2026) ---------- */
const LINES=[
{id:'raz25',brand:'RAZ',line:'LTX 25K',aka:'formerly DC25000',puffs:'25,000 puffs',strength:'5%',editions:[
 ['Core',['Blue Razz Ice','Watermelon Ice','Fire & Ice','Black & Blue Lime Ice','Orange Berry Lime Ice','Miami Mint','New York Mint',"Pink Lemonade Minty O's",'Sour Apple Ice','Wintergreen','Dragon Straw Nana','Blueberry Yummy','Razzle Dazzle','Tobacco','Georgia Peach','Sour Raspberry Watermelon','Sour Watermelon Peach','Blueberry Watermelon','Night Crawler','Black Cherry Peach','Bangin Sour Berries','Strawberry Kiwi Pear','Iced Blue Dragon','Orange Mango','Raspberry Limeade','Mango Loco','Strawberry Orange Tang','Sour Apple Watermelon','Rainbow Rain','Strawberry Burst','Cherry Strapple']],
 ['Gush Edition',['Blue Raz Gush','Strawberry Peach Gush','Triple Berry Gush','Tropical Gush','White Grape Gush']],
 ['Punch Edition',['Blueberry Punch','Sour Raspberry Punch','Triple Berry Punch','Orange Pineapple Punch','Hawaiian Punch']],
 ['Frozen Edition',['Frozen Banana','Frozen Cherry Apple','Frozen Dragonfruit Lemon','Frozen Juicy Strawberry','Frozen Raspberry Watermelon']],
 ['Clear Edition',['Clear','Clear Diamond','Clear Sapphire']],
 ['Seasonal',['Strawberry Granola','Key Lime Pie']]],
 alt:[['Zero Nicotine','0%',['Strawberry Burst','Razzle Dazzle','New York Mint','Blueberry Watermelon','Bangin Sour Berries']]]},
{id:'feen50',brand:'FEEN',line:'50K',aka:'',puffs:'50,000 puffs',strength:'5%',editions:[
 ['Core',['Blackberry Ice','Blue Razz Ice','Blueberry Lemonade','Blueberry Watermelon','Cherry Bomb','Dragon Melon','Florida Lush','Frozen Kiwi Lemonade','Frozen Pina Colada','Ice Mint','Juicy Peach Ice','Kiwi Watermelon','Mango Colada','Mexico Mango','Miami Mint','Polar Ice','Red Love','Sour Apple Ice','Strawberry Banana','Strawberry Kiwi','Strawberry Lemonade','Strawberry Mango','Strawberry Watermelon','Summer Love','Watermelon Ice','White Gummy Ice','White Peach Raspberry']]],
 alt:[['2% Nicotine','2%',['Blackberry Ice','Blue Razz Ice','Grape Ice','Juicy Peach Ice','Mexico Mango','Miami Mint','Polar Ice','Strawberry Banana']]]},
{id:'beri50',brand:'Beri',line:'Crush 50K',aka:'',puffs:'50,000 puffs',strength:'5%',editions:[
 ['Core',['Banana Taffy','Blue Razz Ice','Blue Sour Beri','Cherry B-Pop','Grape Ice','Green Apple','Juicy Peach','Mango Bomb','Melon Dragon Slush','Miami Mint','OG Lemonade','Polar Ice','Sour Neon Fab','Strawberry Cream','Strawberry Watermelon','Summer Glacier','Super Mint','Triple Berry','Tropical Gummy','Watermelon Ice','Watermelon Refresh','White Strawberry']],
 ['Winter Edition',['Alaskan Mint','Cherry Cola Gami','Cran Apple Smash','Punch Ice','White Gami']],
 ['Summer Edition',['Berry Peach Gush','Blue Coconut','Blueberry Watermelon','Pineapple Passion Punch','Sour Watermelon Gami']]],
 alt:[['Zero Nicotine','0%',['Blue Razz Ice','Grape Ice','Miami Mint','Strawberry Watermelon','Triple Berry']]]}];
const FAMILIES=['Fruit','Ice & mint','Sour','Candy','Tropical','Drinks','Dessert','Clear','Tobacco'];
function fam(f){
  const r=[['Clear',/^Clear/],['Tobacco',/Tobacco/],['Ice & mint',/Mint|Wintergreen|Polar Ice|Glacier|Fire & Ice|Minty/],['Sour',/Sour|Bangin/],['Dessert',/Cream|Pie|Granola|Colada|Taffy/],
    ['Drinks',/Lemonade|Limeade|Punch|Tang|Cola|Refresh/],['Candy',/Gush|Gumm|Gami|Yummy|B-Pop|Razzle|Rainbow|Night Crawler|Cherry Bomb|Love|Smash/],
    ['Tropical',/Mango|Pineapple|Pina|Dragon|Hawaiian|Coconut|Tropical|Passion|Florida|Lush/]];
  for(const [n,re] of r)if(re.test(f))return n;return 'Fruit';
}
const icy=f=>/Ice|Iced|Frozen|Polar|Glacier|Mint|Slush|Wintergreen/.test(f);
const slug=s=>s.toLowerCase().replace(/&/g,'and').replace(/[^a-z0-9]+/g,'-').replace(/^-|-$/g,'');
function buildCatalog(){
  const out=[];
  for(const L of LINES){
    for(const [ed,fl] of L.editions)for(const f of fl)out.push({id:L.id+'-'+slug(f),lineId:L.id,brand:L.brand,line:L.line,flavor:f,puffs:L.puffs,strength:L.strength,edition:ed,family:fam(f),icy:icy(f),active:true});
    for(const [ed,st,fl] of L.alt)for(const f of fl)out.push({id:L.id+'-'+slug(f)+'-'+st.replace('%',''),lineId:L.id,brand:L.brand,line:L.line,flavor:f,puffs:L.puffs,strength:st,edition:ed,family:fam(f),icy:icy(f),active:true});
  }
  return out;
}
