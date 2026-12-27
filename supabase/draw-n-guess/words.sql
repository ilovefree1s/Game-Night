-- Draw N Guess: the words. Level 1 easy, 2 medium, 3 hard, split by ; and after a | come other answers that count.
-- To add your own, put them at the END of a list and run this again.
insert into draw.words (id, level, w)
select l.level * 1000 + x.n, l.level, btrim(x.w, E' \r\n')
from (values
(1, 'cat|kitty;dog|puppy;fish;bird;cow;pig;horse|pony;duck;snake;spider;butterfly;turtle|tortoise;rabbit|bunny;snail;bee;elephant;giraffe;octopus;whale;shark;mouse;frog;
penguin;owl;lion;monkey;crab;dinosaur;caterpillar;ladybug;sun;moon;star;cloud;rain;rainbow;snowman;snowflake;lightning|lightning bolt;tree;flower;leaf;cactus;mushroom;
mountain;volcano;island;house|home;door;window;chair;table;bed;lamp;clock;key;book;pencil;scissors;umbrella;balloon;kite;ball;drum;guitar;bell;candle;cup|mug;fork;spoon;
knife;plate;bottle;hat;shoe;sock;shirt|t-shirt;pants|jeans;dress;glasses;ring;crown;tie|necktie;glove;mitten;car;bus;truck;train;bicycle|bike;boat;airplane|plane|jet;
rocket|rocket ship|spaceship;helicopter;tractor;skateboard;wheel|tire;apple;banana;orange;pear;strawberry;cherry|cherries;grapes;watermelon;pineapple;carrot;corn;egg;
pizza;hamburger|burger;hot dog;taco;ice cream|ice cream cone;cake;cupcake;donut|doughnut;cookie;lollipop|sucker;bread;cheese;eye;nose;mouth|lips;ear;hand;foot;tooth;heart;
bone;ghost;robot;alien;angel;witch;pirate;clown;baby;king;queen;ladder;bridge;fence;anchor;flag;sword;hammer;saw;broom;bucket;rope;box;gift|present;camera;
phone|cell phone|telephone;television|tv;computer|laptop;battery;light bulb|lightbulb;fire|flame;campfire;tent;pumpkin|jack-o-lantern;zipper;button;basketball;football;
baseball;swing;slide;feather;egg carton;smile|smiley face;stop sign;traffic light|stoplight;mailbox|mail box;trash can|garbage can|trash;toilet;bathtub|bath;toothbrush'),
(2, 'lighthouse;treasure map;roller coaster;ferris wheel;hot air balloon;sandcastle|sand castle;waterfall;tornado;igloo;castle;windmill;barn;skyscraper;pyramid;playground;
swimming pool|pool;fishing;fishing pole|fishing rod;camping;bowling;golf;tennis;hockey;boxing;surfing;skiing;ice skating;jump rope;karate;yoga;juggling;magician;astronaut;
firefighter|fireman;police officer|cop|policeman;chef|cook;dentist;doctor;farmer;cowboy;ninja;mermaid;unicorn;dragon;vampire;zombie;werewolf;mummy;scarecrow;superhero;
snowboard;surfboard;scuba diver|diver;parachute|skydiving;submarine;sailboat;canoe;motorcycle;ambulance;fire truck;school bus;garbage truck;bulldozer;race car;
limousine|limo;tank;jellyfish;seahorse;lobster;kangaroo;koala;camel;zebra;gorilla;flamingo;peacock;parrot;ostrich;hedgehog|porcupine;squirrel;beaver;skunk;raccoon;bat;
scorpion;ant;mosquito;dragonfly;grasshopper;starfish;dolphin;alligator|crocodile;wolf;bear;panda;sloth;deer;moose;rooster;turkey;eagle;swan;popcorn;french fries|fries;
spaghetti|noodles;sushi;pancakes;bacon;pretzel;sandwich;peanut butter;birthday cake;milkshake;coffee;lemonade;ketchup;salt and pepper;toaster;microwave;
refrigerator|fridge;blender;washing machine|washer;vacuum|vacuum cleaner;iron;hair dryer|blow dryer;couch|sofa;rocking chair;bunk bed;pillow;blanket;alarm clock;mirror;
chandelier;fireplace;chimney;stairs|staircase;elevator;garage;doorbell;keyhole;padlock|lock;treasure chest|treasure;wallet;purse|handbag;backpack;suitcase|luggage;
high heels|heels;flip flops|sandals;cowboy hat;baseball cap|cap;necklace;earrings;sunglasses;mustache|moustache;beard;ponytail;haircut;tattoo;lipstick;bandage|band-aid;
wheelchair;crutches;x-ray|xray;skeleton;brain;muscle;fingerprint;handshake;high five;headphones;microphone;piano;violin;trumpet;saxophone;harmonica;bagpipes;record player;
disco ball;fireworks;birthday party;wedding;halloween;christmas tree;stocking;santa claus|santa;reindeer;easter egg;turkey dinner;parade;circus;zoo;aquarium;library;
hospital;airport;gas station;grocery store|supermarket;movie theater|cinema;haunted house;graveyard|cemetery;jail|prison;desert;jungle;beach;palm tree;coconut;beehive;
bird nest|nest;spider web|spiderweb|cobweb;dog house|doghouse;fishbowl|fish bowl;lawn mower|lawnmower;wheelbarrow;shovel;flashlight;binoculars;telescope;magnifying glass;
compass;globe;calculator;paint brush|paintbrush;easel;crayon;stapler;paper clip|paperclip;envelope;newspaper;typewriter;dice;playing cards|cards;chess;puzzle;yo-yo;
teddy bear;puppet;slingshot;bow and arrow;boomerang;trampoline;seesaw|teeter totter;merry-go-round|carousel;water slide;bubble bath|bubbles;shower;sneeze;snoring;
nightmare;sleepwalking;picnic;barbecue|bbq|grill;marshmallow;snowball fight;sled|sledding;hockey stick;trophy;medal;referee;cheerleader;finish line;stadium;tug of war'),
(3, 'gravity;time travel|time machine;jealousy;déjà vu;traffic jam;hibernation|hibernate;solar system;black hole;eclipse;electricity;evolution;global warming;recycling|recycle;
earthquake;avalanche;quicksand;tsunami;northern lights;drought;hurricane;invisible|invisible man;shadow;reflection;echo;silence;secret;surprise;boredom|bored;homesick;
brainstorm;daydream|daydreaming;stage fright;cold feet;butterflies in your stomach;piece of cake;raining cats and dogs;couch potato;spill the beans;break a leg;
when pigs fly;elephant in the room;hit the road;cat nap;bookworm;night owl;early bird;copycat;scapegoat;wild goose chase;needle in a haystack;double dip;brain freeze;
pinky promise;blind date;first date;speed dating;honeymoon;divorce;babysitter;family reunion;mother-in-law;identical twins|twins;midlife crisis;garage sale|yard sale;
road trip;jet lag;lost luggage;speeding ticket;flat tire;parallel parking;car wash;hitchhiker;carpool;job interview;overtime;lunch break;boss;lazy;hangover;food poisoning;
leftovers;food fight;all you can eat|buffet;tip jar;coupon;black friday;bankruptcy|broke;lottery;poker face;high score;video game;password;selfie;wifi|wi-fi;autocorrect;
power outage|blackout;low battery;group chat;photobomb;karaoke;air guitar;rock band;stand-up comedy|comedian;magic trick;ventriloquist;tightrope|tightrope walker;
escape room;hide and seek;musical chairs;simon says;truth or dare;rock paper scissors;staring contest;hot potato;capture the flag;home run;slam dunk;hole in one;
photo finish;overtime win;armchair quarterback;benchwarmer;personal trainer;marathon;sunburn;goosebumps;hiccups;bad breath;bed head|bedhead;wedgie;toothache;
stomach ache|stomachache;allergies;fever;claustrophobia;insomnia;sleep talking;tooth fairy;monster under the bed;boogeyman;urban legend;bigfoot|sasquatch;
loch ness monster;crop circles;alien abduction;fountain of youth;pot of gold;message in a bottle;desert island;shipwreck;pirate ship;buried treasure;crime scene;
bank robbery;getaway car;undercover|spy;lie detector;jury duty;witness;prison break;guard dog;witch doctor;crystal ball;fortune teller;voodoo doll;haunted doll;
zombie apocalypse;end of the world;world record;weekend;monday morning;yesterday;birthday suit;thunder;wind;gossip;peer pressure;practical joke|prank;april fools;
whoopee cushion;knock knock joke;dad joke;awkward;charades;third wheel;personal space;cutting in line;elevator music;out of order;lost and found;do not disturb;happy hour;
last call;designated driver')) l(level, list), unnest(string_to_array(l.list, ';')) with ordinality x(w, n)
on conflict (id) do update set level = excluded.level, w = excluded.w;
