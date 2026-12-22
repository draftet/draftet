import { Icon, type IconProps } from "@iconify/react";

type AppIconProps = Omit<IconProps, "height" | "icon" | "width"> & {
  icon: IconProps["icon"];
  size?: number | string;
};

export function AppIcon({ className, icon, size = 18, ...props }: AppIconProps) {
  return (
    <Icon
      {...props}
      aria-hidden="true"
      className={["app-icon", className].filter(Boolean).join(" ")}
      height={size}
      icon={icon}
      width={size}
    />
  );
}
