import type { ButtonHTMLAttributes, PropsWithChildren } from "react";

type ButtonVariant = "primary" | "ghost" | "default";

type ButtonProps = PropsWithChildren<
  ButtonHTMLAttributes<HTMLButtonElement> & {
    variant?: ButtonVariant;
  }
>;

export function Button({ children, className, variant = "default", ...props }: ButtonProps) {
  return (
    <button className={["button", className].filter(Boolean).join(" ")} data-variant={variant} {...props}>
      {children}
    </button>
  );
}
