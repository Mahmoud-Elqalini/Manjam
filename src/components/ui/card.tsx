import * as React from 'react'

export function Card({ className = '', children, ...props }: React.HTMLAttributes<HTMLDivElement>) {
  return (
    <div
      className={`rounded-xl border border-border dark:border-border bg-surface/80 text-text shadow-sm backdrop-blur-md ${className}`}
      {...props}
    >
      {children}
    </div>
  )
}
