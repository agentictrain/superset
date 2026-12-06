# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements.  See the NOTICE file
# distributed with this work for additional information
# regarding copyright ownership.  The ASF licenses this file
# to you under the Apache License, Version 2.0 (the
# "License"); you may not use this file except in compliance
# with the License.  You may obtain a copy of the License at
#
#   http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing,
# software distributed under the License is distributed on an
# "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
# KIND, either express or implied.  See the License for the
# specific language governing permissions and limitations
# under the License.
"""``login_count`` on the user PUT schema: valid, invalid and omitted values."""

from typing import Any

import pytest
from marshmallow import ValidationError


def _schema() -> Any:
    from superset.security.manager import SupersetUserApi

    return SupersetUserApi.edit_model_schema


def test_login_count_valid_value_is_accepted() -> None:
    assert _schema().load({"login_count": 7}) == {"login_count": 7}


def test_login_count_zero_is_accepted() -> None:
    assert _schema().load({"login_count": 0}) == {"login_count": 0}


@pytest.mark.parametrize("value", [-1, 1.5, "abc", None, True])
def test_login_count_invalid_value_is_rejected(value: Any) -> None:
    with pytest.raises(ValidationError) as excinfo:
        _schema().load({"login_count": value})

    messages = excinfo.value.messages
    assert "login_count" in messages
    assert "Unknown field." not in messages["login_count"]


def test_login_count_omitted_is_left_out() -> None:
    assert "login_count" not in _schema().load({"first_name": "New"})
