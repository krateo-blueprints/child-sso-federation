# Lists every role assignment of a user that is NOT the one allowed assignment: role $mid on project $pid.
# Input: the body of GET /v3/role_assignments?user.id=<id> (direct assignments only).
# Output: one compact JSON object per offending assignment (empty output = the user holds only that one,
# or nothing yet). The scope is reported as project:<id>, domain:<id>, system:<name> or unknown.
.role_assignments[]?
| select(((.role.id == $mid) and (.scope.project.id == $pid) and ((.scope | keys) == ["project"])) | not)
| {role: (.role.name // .role.id),
   scope: (if .scope.project then "project:" + .scope.project.id
           elif .scope.domain then "domain:" + .scope.domain.id
           elif .scope.system then "system:" + (.scope.system | keys | join(","))
           else "unknown" end)}
