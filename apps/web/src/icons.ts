import leaf from "@iconify-icons/majesticons/leaf-3-angled-line";
import burger from "@iconify-icons/majesticons/burger-line";
import car from "@iconify-icons/majesticons/car-line";
import puzzle from "@iconify-icons/majesticons/puzzle-line";
import heart from "@iconify-icons/majesticons/heart-line";
import flag from "@iconify-icons/majesticons/flag-line";
import addColumn from "@iconify-icons/majesticons/add-column-line";
import arrowDown from "@iconify-icons/majesticons/arrow-down-line";
import arrowUp from "@iconify-icons/majesticons/arrow-up-line";
import analytics from "@iconify-icons/majesticons/analytics-line";
import barcode from "@iconify-icons/majesticons/barcode-2-line";
import calendar from "@iconify-icons/majesticons/calendar-line";
import check from "@iconify-icons/majesticons/check-line";
import checkboxList from "@iconify-icons/majesticons/checkbox-list-line";
import chevronDown from "@iconify-icons/majesticons/chevron-down-line";
import chevronLeft from "@iconify-icons/majesticons/chevron-left-line";
import chevronRight from "@iconify-icons/majesticons/chevron-right-line";
import chevronsLeft from "@iconify-icons/majesticons/chevron-double-left-line";
import close from "@iconify-icons/majesticons/close-line";
import clock from "@iconify-icons/majesticons/clock-line";
import code from "@iconify-icons/majesticons/code-block-line";
import columns from "@iconify-icons/majesticons/view-columns-line";
import filter from "@iconify-icons/majesticons/filter-line";
import lock from "@iconify-icons/majesticons/lock-line";
import unlock from "@iconify-icons/majesticons/lock-open-line";
import more from "@iconify-icons/majesticons/dots-horizontal-line";
import sort from "@iconify-icons/majesticons/sort-vertical-line";
import conversation from "@iconify-icons/majesticons/chat-text-line";
import database from "@iconify-icons/majesticons/database-line";
import page from "@iconify-icons/majesticons/note-text-line";
import edit from "@iconify-icons/majesticons/edit-pen-2-line";
import expand from "@iconify-icons/majesticons/arrows-expand-full-line";
import externalLink from "@iconify-icons/majesticons/external-link-line";
import folder from "@iconify-icons/majesticons/folder-line";
import cloud from "@iconify-icons/majesticons/cloud-line";
import gitBranch from "@iconify-icons/majesticons/git-branch-line";
import gitMerge from "@iconify-icons/majesticons/git-merge-line";
import emojiHappy from "@iconify-icons/majesticons/emoji-happy-line";
import image from "@iconify-icons/majesticons/image-line";
import hashtag from "@iconify-icons/majesticons/hashtag-line";
import sparkles from "@iconify-icons/majesticons/sparkles-line";
import lightBulb from "@iconify-icons/majesticons/light-bulb-line";
import link from "@iconify-icons/majesticons/link-line";
import listBox from "@iconify-icons/majesticons/list-box-line";
import login from "@iconify-icons/majesticons/login-line";
import logout from "@iconify-icons/majesticons/logout-line";
import menu from "@iconify-icons/majesticons/dots-horizontal-line";
import minus from "@iconify-icons/majesticons/minus-line";
import open from "@iconify-icons/majesticons/open-line";
import panel from "@iconify-icons/majesticons/menu-expand-left-line";
import plus from "@iconify-icons/majesticons/plus-line";
import quote from "@iconify-icons/majesticons/comment-text-line";
import robot from "@iconify-icons/majesticons/robot-line";
import radioList from "@iconify-icons/majesticons/radio-list-line";
import send from "@iconify-icons/majesticons/send-line";
import search from "@iconify-icons/majesticons/search-line";
import settings from "@iconify-icons/majesticons/settings-cog-line";
import table from "@iconify-icons/majesticons/table-line";
import text from "@iconify-icons/majesticons/text-line";
import trash from "@iconify-icons/majesticons/delete-bin-line";
import upload from "@iconify-icons/majesticons/cloud-upload-line";
import undo from "@iconify-icons/majesticons/undo-line";
import redo from "@iconify-icons/majesticons/redo-line";
import keyboardHide from "@iconify-icons/majesticons/keyboard-line";
import userAdd from "@iconify-icons/majesticons/user-add-line";
import user from "@iconify-icons/majesticons/user-line";
import window from "@iconify-icons/majesticons/textbox-line";
import star from "@iconify-icons/majesticons/star-line";
import starFilled from "@iconify-icons/majesticons/star";
import eye from "@iconify-icons/majesticons/eye-line";
import eyeOff from "@iconify-icons/majesticons/eye-off-line";
import bell from "@iconify-icons/majesticons/bell-line";
import inbox from "@iconify-icons/majesticons/inbox-line";
import archive from "@iconify-icons/majesticons/archive-line";
import checkCircle from "@iconify-icons/majesticons/check-circle-line";
import alertCircle from "@iconify-icons/majesticons/alert-circle-line";
import colorSwatch from "@iconify-icons/majesticons/color-swatch-line";
import key from "@iconify-icons/majesticons/key-line";
import users from "@iconify-icons/majesticons/users-line";
import shieldCheck from "@iconify-icons/majesticons/shield-check-line";

/** Six dots, the drag handle; Majesticons has none. */
// Majesticons' menu-line, drawn as large as chevron-double-left-line: the sidebar shows them in
// one place, one for the other.
const hamburger = {
  width: 24,
  height: 24,
  body: '<path fill="none" stroke="currentColor" stroke-linecap="round" stroke-width="2" d="M5 6.5h14M5 12h14M5 17.5h14"/>',
};
const grip = {
  width: 24,
  height: 24,
  body: '<g fill="currentColor">' + [6, 12, 18].map((y) => `<circle cx="9" cy="${y}" r="1.6"/><circle cx="15" cy="${y}" r="1.6"/>`).join("") + "</g>",
};

/** Majesticons' cloud, struck through: offline. */
const cloudOff = {
  ...cloud,
  body: cloud.body.replace("/>", "/><path fill=\"none\" stroke=\"currentColor\" stroke-linecap=\"round\" stroke-width=\"2\" d=\"M3 3l18 18\"/>"),
};

export const appIcons = {
  leaf,
  burger,
  car,
  puzzle,
  heart,
  flag,
  star,
  starFilled,
  addColumn,
  analytics,
  arrowDown,
  arrowUp,
  barcode,
  calendar,
  check,
  checkboxList,
  chevronDown,
  chevronLeft,
  chevronRight,
  chevronsLeft,
  hamburger,
  close,
  clock,
  code,
  columns,
  filter,
  lock,
  unlock,
  more,
  sort,
  conversation,
  database,
  page,
  edit,
  expand,
  externalLink,
  eye,
  eyeOff,
  folder,
  cloudOff,
  gitBranch,
  gitMerge,
  grip,
  hashtag,
  emojiHappy,
  image,
  lightBulb,
  sparkles,
  link,
  listBox,
  login,
  logout,
  menu,
  minus,
  open,
  panel,
  plus,
  quote,
  radioList,
  robot,
  send,
  search,
  settings,
  table,
  text,
  trash,
  upload,
  user,
  userAdd,
  undo,
  redo,
  keyboardHide,
  window,
  bell,
  inbox,
  archive,
  checkCircle,
  alertCircle,
  colorSwatch,
  key,
  users,
  shieldCheck,
} as const;
