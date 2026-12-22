import React from "react";
import {
  Button as AriaButton,
  Dialog as AriaDialog,
  DialogTrigger,
  Header,
  Menu as AriaMenu,
  MenuItem as AriaMenuItem,
  MenuSection,
  MenuTrigger,
  Modal as AriaModal,
  ModalOverlay,
  Popover as AriaPopover,
  Separator,
  SubmenuTrigger,
  type ButtonProps,
  type MenuItemProps,
  type PopoverProps,
} from "react-aria-components";

// Dialogs, menus and popovers on React Aria: focus moves in and back out, Tab stays inside a
// modal, Escape and a press outside close the top one, the page behind doesn't scroll, and menus
// are walked with the arrow keys. They keep the app's own classes for their look.

/** The button that opens a `Menu` or `Popover` (they need React Aria's press events). */
export const TriggerButton = React.forwardRef<HTMLButtonElement, ButtonProps>(function TriggerButton(props, ref) {
  return <AriaButton ref={ref} {...props} />;
});

type Labelled = { "aria-label"?: string; "aria-labelledby"?: string };

/**
 * A modal dialog over the page. `backdropClassName` is the full-screen layer behind it,
 * `className` the dialog itself.
 */
export function Modal({
  className,
  backdropClassName,
  onClose,
  dismissable = true,
  "data-mode": mode,
  children,
  ...label
}: Labelled & {
  className: string;
  backdropClassName: string;
  /** Set on the backdrop and the dialog, for their styles. */
  "data-mode"?: string;
  onClose: () => void;
  /** A press outside closes it; off where that would lose work. */
  dismissable?: boolean;
  children: React.ReactNode;
}) {
  return <ModalOverlay
    className={backdropClassName}
    data-mode={mode}
    isOpen
    isDismissable={dismissable}
    onOpenChange={(open) => { if (!open) onClose(); }}
  >
    <AriaModal className="overlay-modal">
      <AriaDialog className={className} data-mode={mode} {...label}>{children}</AriaDialog>
    </AriaModal>
  </ModalOverlay>;
}

/**
 * A button that opens a menu. `trigger` is the button (a React Aria `Button`, or any element
 * that takes `onPress`); items are `MenuItem`s, `MenuSeparator`s and `MenuGroup`s.
 */
export function Menu({
  trigger,
  className,
  placement = "bottom start",
  isOpen,
  onOpenChange,
  children,
  ...label
}: Labelled & {
  trigger: React.ReactElement;
  className?: string;
  placement?: PopoverProps["placement"];
  isOpen?: boolean;
  onOpenChange?: (open: boolean) => void;
  children: React.ReactNode;
}) {
  return <MenuTrigger isOpen={isOpen} onOpenChange={onOpenChange}>
    {trigger}
    <AriaPopover className="overlay-popover" placement={placement} offset={4}>
      <AriaMenu className={["overlay-menu", className].filter(Boolean).join(" ")} {...label}>{children}</AriaMenu>
    </AriaPopover>
  </MenuTrigger>;
}

/** Menu items inside a `Popover`, next to other content. */
export function MenuList({ className, children, ...label }: Labelled & { className?: string; children: React.ReactNode }) {
  return <AriaMenu className={["overlay-menu-list", className].filter(Boolean).join(" ")} {...label}>{children}</AriaMenu>;
}

/** Closes the context menu around: React Aria doesn't close a standalone menu from its submenus. */
const CloseContextMenu = React.createContext<(() => void) | null>(null);

export function MenuItem({ className, onAction, ...props }: MenuItemProps & { className?: string }) {
  const close = React.useContext(CloseContextMenu);
  return <AriaMenuItem
    className={["overlay-menu-item", className].filter(Boolean).join(" ")}
    onAction={() => {
      onAction?.();
      close?.();
    }}
    {...props}
  />;
}

export function MenuSeparator() {
  return <Separator className="menu-separator" />;
}

export function MenuGroup({ className, title, children, ...label }: Labelled & { className?: string; title?: string; children: React.ReactNode }) {
  return <MenuSection className={className} {...label}>
    {title && <Header className="overlay-menu-header">{title}</Header>}
    {children}
  </MenuSection>;
}

/** A button that opens a non-modal panel (a form, a list with more than actions). */
export function Popover({
  trigger,
  className,
  placement = "bottom start",
  isOpen,
  onOpenChange,
  children,
  ...label
}: Labelled & {
  trigger: React.ReactElement;
  className?: string;
  placement?: PopoverProps["placement"];
  isOpen?: boolean;
  onOpenChange?: (open: boolean) => void;
  children: React.ReactNode | ((close: () => void) => React.ReactNode);
}) {
  return <DialogTrigger isOpen={isOpen} onOpenChange={onOpenChange}>
    {trigger}
    <AriaPopover className="overlay-popover" placement={placement} offset={4}>
      <AriaDialog className={["overlay-panel", className].filter(Boolean).join(" ")} {...label}>
        {typeof children === "function" ? ({ close }) => children(close) : children}
      </AriaDialog>
    </AriaPopover>
  </DialogTrigger>;
}

/**
 * A panel at `anchor`, an element that isn't a React Aria trigger (the block handle, which is also
 * dragged), open while it's rendered. A press outside closes it, one on the anchor too.
 */
export function AnchoredPanel({
  anchor,
  className,
  placement = "bottom start",
  onClose,
  children,
  ...label
}: Labelled & {
  anchor: React.RefObject<HTMLElement | null>;
  className?: string;
  placement?: PopoverProps["placement"];
  onClose: () => void;
  children: React.ReactNode;
}) {
  return <AriaPopover
    className="overlay-popover"
    triggerRef={anchor}
    placement={placement}
    offset={4}
    isOpen
    onOpenChange={(open) => { if (!open) onClose(); }}
  >
    <AriaDialog className={["overlay-panel", className].filter(Boolean).join(" ")} {...label}>{children}</AriaDialog>
  </AriaPopover>;
}

/** A menu item that opens a submenu beside it. */
export function Submenu({ label, icon, children }: { label: string; icon?: React.ReactNode; children: React.ReactNode }) {
  return <SubmenuTrigger>
    <AriaMenuItem className="overlay-menu-item overlay-submenu-item" textValue={label}>
      {icon ?? <span />}
      <span>{label}</span>
    </AriaMenuItem>
    <AriaPopover className="overlay-popover" offset={-4}>
      <AriaMenu className="overlay-menu">{children}</AriaMenu>
    </AriaPopover>
  </SubmenuTrigger>;
}

/**
 * A menu opened with a right click (or a long press on touch screens) on its children, at the
 * pointer. Its items are `MenuItem`s, like `Menu`'s.
 */
export function ContextMenu({ label, items, children }: { label: string; items: () => React.ReactNode; children: React.ReactElement }) {
  const [at, setAt] = React.useState<{ x: number; y: number } | null>(null);
  const anchor = React.useRef<HTMLSpanElement>(null);
  const longPress = React.useRef<number | undefined>(undefined);
  const open = (x: number, y: number) => setAt({ x, y });
  const child = React.Children.only(children) as React.ReactElement<React.HTMLAttributes<HTMLElement>>;

  return <>
    {React.cloneElement(child, {
      onContextMenu: (event: React.MouseEvent<HTMLElement>) => {
        event.preventDefault();
        open(event.clientX, event.clientY);
      },
      onTouchStart: (event: React.TouchEvent<HTMLElement>) => {
        child.props.onTouchStart?.(event);
        const touch = event.touches[0];
        window.clearTimeout(longPress.current);
        longPress.current = window.setTimeout(() => open(touch.clientX, touch.clientY), 500);
      },
      onTouchEnd: (event: React.TouchEvent<HTMLElement>) => {
        child.props.onTouchEnd?.(event);
        window.clearTimeout(longPress.current);
      },
      onTouchMove: (event: React.TouchEvent<HTMLElement>) => {
        child.props.onTouchMove?.(event);
        window.clearTimeout(longPress.current);
      },
    })}
    {at && <>
      <span ref={anchor} className="context-menu-anchor" style={{ left: at.x, top: at.y }} />
      <AriaPopover
        className="overlay-popover"
        triggerRef={anchor}
        placement="bottom start"
        offset={2}
        isOpen
        onOpenChange={(isOpen) => { if (!isOpen) setAt(null); }}
      >
        <CloseContextMenu.Provider value={() => setAt(null)}>
          <AriaMenu className="overlay-menu" aria-label={label} autoFocus="first" onClose={() => setAt(null)}>{items()}</AriaMenu>
        </CloseContextMenu.Provider>
      </AriaPopover>
    </>}
  </>;
}
