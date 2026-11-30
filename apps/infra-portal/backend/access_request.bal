// Copyright (c) 2026 WSO2 LLC. (https://www.wso2.com).
//
// WSO2 LLC. licenses this file to you under the Apache License,
// Version 2.0 (the "License"); you may not use this file except
// in compliance with the License.
// You may obtain a copy of the License at
//
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing,
// software distributed under the License is distributed on an
// "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
// KIND, either express or implied.  See the License for the
// specific language governing permissions and limitations
// under the License.

import infra_portal.authorization;
import infra_portal.database as db;
import infra_portal.scim;

# Resolve the caller's GitHub user id from the JWT, then from the IdP when missing.
#
# + userInfo - Authenticated caller
# + return - GitHub user id, () when unlinked, or error when the IdP lookup fails
isolated function resolveGithubUserId(authorization:CustomJwtPayload userInfo) returns string?|error {
    string? githubUserId = userInfo.githubUserId;
    if githubUserId is string && githubUserId != "" {
        return githubUserId;
    }
    return scim:getLinkedGithubUserId(userInfo.email);
}

# Whether the caller may approve or reject this access request.
# Admins and the assigned repo team lead may review. The lead does not need the approver role.
#
# + userInfo - Authenticated caller
# + request - Access request being reviewed
# + return - true when the caller may review
isolated function canReviewAccessRequest(authorization:CustomJwtPayload userInfo, db:AccessRequest request)
    returns boolean {
    if authorization:checkPermissions([authorization:authorizedRoles.admin], userInfo.groups) {
        return true;
    }
    return userInfo.email.equalsIgnoreCaseAscii(request.leadEmail);
}
