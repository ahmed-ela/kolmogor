import type { SidebarAgentStatus, SidebarTaskActivity } from './sidebarActivity';

export function TaskActivityIndicator({ task, status, overAvatar = false }: {
  task: SidebarTaskActivity; status: SidebarAgentStatus; overAvatar?: boolean;
}) {
  const working = status === 'working';
  const unread = status === 'ready';
  return <>
    {working && (overAvatar
      ? <span className="task-row-spinner-badge" title={task.status} aria-hidden="true"><span className="task-row-spinner" /></span>
      : <span className="task-row-spinner" title={task.status} aria-hidden="true" />)}
    {unread && <span className="task-row-unread" title="Completed, unread" aria-hidden="true" />}
    <span className="sr-only">{unread ? 'Completed, unread' : task.status}</span>
  </>;
}
