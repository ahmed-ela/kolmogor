import ArrowUp from '@octanejs/lucide/icons/arrow-up';
import ArrowDown from '@octanejs/lucide/icons/arrow-down';
import Bot from '@octanejs/lucide/icons/bot';
import Check from '@octanejs/lucide/icons/check';
import ChevronLeft from '@octanejs/lucide/icons/chevron-left';
import ChevronRight from '@octanejs/lucide/icons/chevron-right';
import Copy from '@octanejs/lucide/icons/copy';
import CircleAlert from '@octanejs/lucide/icons/circle-alert';
import CornerUpLeft from '@octanejs/lucide/icons/corner-up-left';
import Ellipsis from '@octanejs/lucide/icons/ellipsis';
import Globe from '@octanejs/lucide/icons/globe';
import Layers from '@octanejs/lucide/icons/layers';
import GripVertical from '@octanejs/lucide/icons/grip-vertical';
import Mic from '@octanejs/lucide/icons/mic';
import Monitor from '@octanejs/lucide/icons/monitor';
import PanelLeftClose from '@octanejs/lucide/icons/panel-left-close';
import PanelLeftOpen from '@octanejs/lucide/icons/panel-left-open';
import PanelRight from '@octanejs/lucide/icons/panel-right';
import Pause from '@octanejs/lucide/icons/pause';
import Pencil from '@octanejs/lucide/icons/pencil';
import Pin from '@octanejs/lucide/icons/pin';
import PinOff from '@octanejs/lucide/icons/pin-off';
import SquarePen from '@octanejs/lucide/icons/square-pen';
import Play from '@octanejs/lucide/icons/play';
import Plus from '@octanejs/lucide/icons/plus';
import RotateCw from '@octanejs/lucide/icons/rotate-cw';
import Search from '@octanejs/lucide/icons/search';
import Settings from '@octanejs/lucide/icons/settings';
import Sparkles from '@octanejs/lucide/icons/sparkles';
import Square from '@octanejs/lucide/icons/square';
import Terminal from '@octanejs/lucide/icons/terminal';
import Trash2 from '@octanejs/lucide/icons/trash-2';
import X from '@octanejs/lucide/icons/x';

// Import only the icons we use, through the same native Octane port as shadcn.
const icons = {
  bot: Bot,
  browser: Globe,
  spaces: Layers,
  check: Check,
  back: ChevronLeft,
  chevron: ChevronRight,
  reload: RotateCw,
  computer: Monitor,
  copy: Copy,
  delete: Trash2,
  down: ArrowDown,
  drag: GripVertical,
  edit: Pencil,
  gear: Settings,
  info: CircleAlert,
  inspect: PanelRight,
  mic: Mic,
  more: Ellipsis,
  pause: Pause,
  pin: Pin,
  unpin: PinOff,
  compose: SquarePen,
  plus: Plus,
  resume: Play,
  search: Search,
  send: ArrowUp,
  sidebarClose: PanelLeftClose,
  sidebarOpen: PanelLeftOpen,
  sparkles: Sparkles,
  steer: CornerUpLeft,
  stop: Square,
  terminal: Terminal,
  x: X,
} as const;

export function Icon({ name, size = 18 }: { name: keyof typeof icons; size?: number }) {
  const LucideIcon = icons[name];
  // The enclosing control/text supplies the accessible name. Icons are decorative.
  return (
    <LucideIcon
      className="icon"
      size={size}
      style={{ width: `${size}px`, height: `${size}px` }}
      strokeWidth={2}
      aria-hidden="true"
      focusable="false"
    />
  );
}
